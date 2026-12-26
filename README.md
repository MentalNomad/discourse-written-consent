> [!WARNING]
> **UNTESTED IN DISCOURSE — experimental plugin. Do not use for real votes or formal notices.**
> This draft has only been exercised with synthetic data. It has never been validated on an installed Discourse site. It cannot send private messages or email, post topic replies, or update a meeting agenda.

# Written Consent for Discourse

This prototype lets a board try a written-consent motion from a post. Board members can vote, withdraw an approval and raise a procedural objection. The poll shows the current ballots, any objections on record, the deadline and a history of simulated notices.

The plugin starts disabled. Use a disposable test database with fictional users, motion text and labels. The exercise stores the original post text, the voting roster, votes, receipts and simulated notices in that database. Keep local site settings, exports and test results out of source control.

## Configure a synthetic site

An administrator selects the groups and rules once per site. Poll authors cannot override them. The setting names below all start with `discourse_excom_polls_`. The existing plugin and setting prefixes are retained for compatibility. You can choose any two distinct custom groups.

| Setting suffix | Default | Use |
| --- | --- | --- |
| `enabled` | Off | Requires the host environment flag `DISCOURSE_EXCOM_SYNTHETIC=1` as well. |
| `synthetic_category_id` | 0 | Set the numeric ID of the isolated exercise category. Zero blocks access. |
| `board_group` | Unset | Members may open motions and vote. |
| `secretary_group` | Unset | Receives simulated notices and alerts. Only this group can cancel a pending notice after a delivery failure. |
| `board_size` | 0 | Enter the expected number of voters. Zero or a mismatch blocks new motions. |
| `minimum_approvals` | 0 | A strict majority of the full roster is always required. A higher minimum can require up to unanimity. |
| `voting_months` | 2 | Initial voting period in calendar months, from 1 to 36. |
| `notice_business_days` | 10 | Full business days after simulated notice, from 1 to 365. |
| `early_object_option` | Off | Turn on to permit objections before the notice period. |
| `time_zone` | `UTC` | IANA time zone for deadlines and displayed times, such as `Europe/Paris`. |
| `holiday_calendar` | `weekdays` | Exclude weekends only, or choose `virginia` to also exclude recurring holidays and observed dates. |
| `extra_holidays` | Blank | Additional closure dates in the selected zone, such as `2030-05-01,2030-05-02`. |
| `organization_label` | Blank | Optional plain text shown in the authorized poll and simulated motion notices. Use one line of at most 100 characters. |

The recurring calendar calculates dates each year. Check the preset before use. One-off closures need explicit dates and changes to recurring holiday rules require a preset update. The software does not determine which rules apply to an organization.

Both groups must be nonempty. Membership may overlap. All members must be active synthetic accounts with usernames beginning `excom_test_`, have access to the post and topic, and be neither staged nor suspended. A secretary outside the board cannot open a motion or vote. Hidden, deleted, archived and private-message sources are ineligible.

## Try a motion

1. As a board fixture, open **Written consent** from the post menu in the exercise category. Opening saves the current wording. Changes to the post or voting roster stop automatic passage for review.
2. Choose **I approve**, **I do not approve** or **I abstain**. Reaching the approval threshold requests a simulated PM for both groups. If support falls below the threshold before the PM exists, voting resumes on the original deadline.
3. The PM creation date is day zero. Counting starts on the next business day. The entire last business day counts. Votes, withdrawals and objections must be recorded before midnight at the start of the following calendar day in the saved time zone.
4. During notice, withdrawing or changing an approval revokes it. A restored majority does not restart the clock. **I object** records a procedural objection that survives later changes to the ballot. It prevents passage and requests discussion at a live meeting.
5. At closing, a motion passes only if notice completed, the approval threshold still holds and there is no procedural objection. The exercise records simulated PM and topic updates for notice, objections and results. Secretary alerts have a separate audience.

Each motion keeps its original group IDs, voting roster, threshold, timing rules, calendar and display label. Changing these site settings affects new motions. Secretary access follows membership in the saved secretary group. The enablement and category restrictions apply immediately. Older exercises without saved calendar options keep their original calendar and announced deadlines.

## Delivery and recovery

The server records a command under a database row lock before processing it. Its receipt time is the database time after taking that lock, in whole seconds. A click or a request waiting for the lock has no durable receipt yet. At the cutoff itself a receipt is too late. A delayed worker drains committed receipts in order before closing. Retries of the same request by the same actor cannot replace a later ballot.

A scheduled sweep checks due motions every minute. The local ledger deduplicates each notice. Failures retry after one, five, fifteen and then sixty minutes, continuing hourly. Three failures flag the secretary once. If formal notice still has not posted by the initial expiry, the motion is cancelled without passage. A notice posted just before expiry starts the full notice period. A delayed opening invitation is suppressed after the cutoff or on review.

The modal shows aggregate counts, procedural objections and the caller's own ballot. It omits other voters' identities, delivery keys, recipient lists and internal audit records. The simulated PM includes the motion text. Use synthetic content only.

## Run the isolated checks

With Node.js 22 or later, run `npm ci --ignore-scripts` and `npm test`. With a local Linux Docker engine, run `bash scripts/storage/run.sh --integration`. The runner builds a test image and uses disposable containers on an internal network. It requires no forum, external database or real user accounts.

See [TESTING.md](TESTING.md) for coverage and the remaining Discourse checks.
