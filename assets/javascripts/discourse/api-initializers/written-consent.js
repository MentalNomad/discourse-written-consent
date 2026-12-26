import { apiInitializer } from "discourse/lib/api";
import ConsentButton from "../components/written-consent-button.gjs";

export default apiInitializer((api) => {
  api.registerValueTransformer("post-menu-buttons", ({ value }) => {
    value.add("written-consent", ConsentButton, { before: "reply" });
  });
});
