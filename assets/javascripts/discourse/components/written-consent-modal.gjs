import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { fn } from "@ember/helper";
import { action } from "@ember/object";
import { ajax } from "discourse/lib/ajax";
import DButton from "discourse/ui-kit/d-button";
import DModal from "discourse/ui-kit/d-modal";
import { i18n } from "discourse-i18n";
import {
  availableChoices,
  consentRequest,
  motionClock,
} from "../lib/written-consent.js";

export default class ConsentModal extends Component {
  @tracked result;
  @tracked busy = false;
  @tracked retryRequest;
  @tracked confirmingCancel = false;

  constructor() {
    super(...arguments);
    this.refresh();
  }

  get motion() {
    return this.result?.motion;
  }

  get organizationLabel() {
    return this.motion.organization_label?.trim();
  }

  get phaseLabel() {
    return i18n(`written_consent.phase.${this.motion.phase}`);
  }

  get deadline() {
    if (this.motion.close_at == null) {
      return null;
    }
    return this.result.clock.format(this.motion.close_at);
  }

  get notices() {
    return [...(this.motion.notices || [])]
      .sort((left, right) => left.created_at - right.created_at)
      .map((notice) => ({
        audience: i18n(`written_consent.audience.${notice.audience}`),
        timestamp: this.result.clock.format(notice.created_at),
        iso: new Date(notice.created_at * 1000).toISOString(),
        body: notice.body,
      }));
  }

  get ballotLabel() {
    return i18n(`written_consent.choice.${this.motion.my_vote || "none"}`);
  }

  get choices() {
    return availableChoices(this.motion).map((choice) => ({
      choice,
      label: `written_consent.choice.${choice}`,
      selected: this.motion.my_vote === choice,
    }));
  }

  async request(command) {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.confirmingCancel = false;
    this.retryRequest = null;
    try {
      const [url, options] = command;
      const result = await ajax(url, {
        ...options,
        ...(options.data ? { data: { ...options.data } } : {}),
      });
      this.result = result.motion
        ? { ...result, clock: motionClock(result.motion.time_zone) }
        : result;
    } catch {
      // Do not display a raw server response or leave stale voting controls.
      this.result = null;
      this.retryRequest = command;
    } finally {
      this.busy = false;
    }
  }

  @action
  refresh() {
    return this.request(consentRequest(this.args.model.postId, "show"));
  }

  @action
  retry() {
    return this.request(this.retryRequest);
  }

  @action
  open() {
    return this.request(consentRequest(this.args.model.postId, "open"));
  }

  @action
  vote(choice) {
    return this.request(
      consentRequest(this.args.model.postId, "ballot", choice)
    );
  }

  @action
  confirmCancellation() {
    this.confirmingCancel = true;
  }

  @action
  cancel() {
    return this.request(consentRequest(this.args.model.postId, "cancel"));
  }

  <template>
    <DModal
      class="written-consent-modal"
      @closeModal={{@closeModal}}
      @title={{i18n "written_consent.title"}}
    >
      <:body>
        <p class="alert alert-info">{{i18n "written_consent.synthetic"}}</p>
        {{#if this.retryRequest}}
          <p role="alert">{{i18n "written_consent.error"}}</p>
          <DButton
            @label="written_consent.retry"
            @action={{this.retry}}
            class="btn-default written-consent-retry"
          />
        {{else if this.motion}}
          <div aria-live="polite">
            {{#if this.organizationLabel}}
              <h3 class="written-consent-organization">{{this.organizationLabel}}</h3>
            {{/if}}
            <p><strong>{{this.phaseLabel}}</strong></p>
            {{#if this.result.clock.fallback}}
              <p class="alert alert-warning written-consent-zone-fallback">
                {{i18n "written_consent.zone_fallback"}}
              </p>
            {{else}}
              <p class="written-consent-zone">
                {{i18n "written_consent.zone"}}
                {{this.result.clock.zone}}
              </p>
            {{/if}}
            {{#if this.deadline}}
              <p class="written-consent-deadline">{{i18n "written_consent.deadline" date=this.deadline}}</p>
            {{/if}}
            <p>{{i18n
                "written_consent.threshold"
                approvals=this.motion.required_approvals
              }}</p>
            <p class="written-consent-ballots">{{i18n
                "written_consent.ballots"
                approve=this.motion.counts.approve
                disapprove=this.motion.counts.disapprove
                abstain=this.motion.counts.abstain
                object=this.motion.counts.object
              }}</p>
            <p class="written-consent-objections">{{i18n
                "written_consent.objections"
                total=this.motion.procedural_objections
              }}</p>
            {{#if this.motion.live_meeting_required}}
              <p class="alert alert-warning">{{i18n
                  "written_consent.meeting"
                }}</p>
            {{/if}}
            {{#if this.motion.my_vote}}
              <p>{{i18n "written_consent.mine" vote=this.ballotLabel}}</p>
            {{/if}}
          </div>
          {{#if this.motion.can_object}}
            <p>{{i18n "written_consent.object_effect"}}</p>
          {{/if}}
          {{#each this.choices as |option|}}
            <DButton
              class="btn-default written-consent-choice"
              data-choice={{option.choice}}
              @action={{fn this.vote option.choice}}
              @label={{option.label}}
              @disabled={{if this.busy true option.selected}}
            />
          {{/each}}
          {{#if this.motion.can_cancel}}
            <p>
              {{#if this.confirmingCancel}}
                {{i18n "written_consent.cancel_warning"}}
                <DButton
                  class="btn-danger"
                  @action={{this.cancel}}
                  @label="written_consent.confirm_cancel"
                  @disabled={{this.busy}}
                />
              {{else}}
                <DButton
                  class="btn-default"
                  @action={{this.confirmCancellation}}
                  @label="written_consent.cancel"
                  @disabled={{this.busy}}
                />
              {{/if}}
            </p>
          {{/if}}
          {{#if this.notices.length}}
            <h3>{{i18n "written_consent.notices"}}</h3>
            <ol class="written-consent-notices">
              {{#each this.notices as |notice|}}
                <li>
                  <strong>{{notice.audience}}</strong>
                  <time datetime={{notice.iso}}>{{notice.timestamp}}</time>
                  <p>{{notice.body}}</p>
                </li>
              {{/each}}
            </ol>
          {{/if}}
        {{else if this.result.can_open}}
          <p>{{i18n "written_consent.open_help"}}</p>
          <DButton
            class="btn-primary"
            @action={{this.open}}
            @label="written_consent.open"
            @disabled={{this.busy}}
          />
        {{else if this.result}}
          <p>{{i18n "written_consent.unavailable"}}</p>
        {{/if}}
        {{#if this.busy}}
          <p role="status">{{i18n "written_consent.wait"}}</p>
        {{/if}}
      </:body>
      <:footer>
        <DButton
          class="btn-default"
          @label="written_consent.refresh"
          @action={{this.refresh}}
          @disabled={{this.busy}}
        />
        <DButton
          class="btn-flat"
          @label="written_consent.close"
          @action={{@closeModal}}
        />
      </:footer>
    </DModal>
  </template>
}
