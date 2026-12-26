import Component from "@glimmer/component";
import { action } from "@ember/object";
import { service } from "@ember/service";
import DButton from "discourse/ui-kit/d-button";
import ConsentModal from "./written-consent-modal.gjs";

export default class ConsentButton extends Component {
  @service modal;

  static shouldRender({ post }) {
    return post.excom_staging_available === true;
  }

  @action
  showConsent() {
    this.modal.show(ConsentModal, { model: { postId: this.args.post.id } });
  }

  <template>
    <DButton
      class="post-action-menu__written-consent"
      ...attributes
      @label="written_consent.button"
      @action={{this.showConsent}}
    />
  </template>
}
