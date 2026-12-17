import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { fn } from "@ember/helper";
import { on } from "@ember/modifier";
import { action } from "@ember/object";
import { service } from "@ember/service";
import { htmlSafe } from "@ember/template";
import DButton from "discourse/components/d-button";
import DModal from "discourse/components/d-modal";
import { ajax } from "discourse/lib/ajax";
import { popupAjaxError } from "discourse/lib/ajax-error";
import { escapeExpression } from "discourse/lib/utilities";
import { i18n } from "discourse-i18n";

export default class DeleteUploadsModal extends Component {
  @service dialog;
  @tracked uploads = [];
  @tracked selectedUploads = [];
  @tracked loaded = false;
  @tracked deleting = false;
  @tracked purgeUrls = null;
  @tracked hiddenWidelyUsed = 0;
  @tracked maxUploadReferences = 0;

  constructor() {
    super(...arguments);
    this.fetchUploads();
  }

  get url() {
    return `/legal_compliance/delete_uploads/${this.args.model.post.id}`;
  }

  async fetchUploads() {
    try {
      const response = await ajax(this.url);
      this.hiddenWidelyUsed = response.hidden_widely_used || 0;
      this.maxUploadReferences = response.max_upload_references || 0;
      this.uploads = response.uploads.map((upload) => ({
        ...upload,
        shortSha1: this.shortenSha1(upload.sha1),
        shortFilename: this.shortenFilename(upload.original_filename),
        source: this.sourceLabel(upload),
      }));
    } catch (error) {
      popupAjaxError(error);
    } finally {
      this.loaded = true;
    }
  }

  get rows() {
    return this.uploads.map((upload) => ({
      ...upload,
      checked: this.selectedUploads.includes(upload.id),
    }));
  }

  get hasNoSelectedUploads() {
    return this.selectedUploads.length === 0 || this.deleting;
  }

  get purgeText() {
    return (this.purgeUrls || []).join("\n");
  }

  sourceLabel(upload) {
    if (upload.in_current_version) {
      return i18n("legal_compliance.delete_uploads_modal.source.current");
    }
    return i18n("legal_compliance.delete_uploads_modal.source.history");
  }

  @action
  toggleUploadSelection(uploadId) {
    if (this.selectedUploads.includes(uploadId)) {
      this.selectedUploads = this.selectedUploads.filter((id) => id !== uploadId);
    } else {
      this.selectedUploads = [...this.selectedUploads, uploadId];
    }
  }

  @action
  async deleteSelectedUploads() {
    await this.submit(false);
  }

  async submit(confirmShared) {
    this.deleting = true;
    try {
      const response = await ajax(this.url, {
        type: "DELETE",
        data: {
          upload_ids: this.selectedUploads,
          confirm_shared: confirmShared,
        },
      });
      this.selectedUploads = [];
      this.uploads = this.uploads.filter(
        (upload) => !response.removed_uploads.includes(upload.id)
      );
      this.purgeUrls = response.purge_urls || [];
    } catch (error) {
      const body = error?.jqXHR?.responseJSON;
      if (
        !confirmShared &&
        error?.jqXHR?.status === 409 &&
        body?.error_type === "shared_uploads"
      ) {
        this.deleting = false;
        const lines = body.shared_uploads.map((upload) =>
          i18n("legal_compliance.delete_uploads_modal.shared.line", {
            filename: upload.original_filename,
            count: upload.other_references,
          })
        );
        const confirmed = await this.dialog.deleteConfirm({
          title: i18n("legal_compliance.delete_uploads_modal.shared.title"),
          // Filenames come from users, so escape every line before joining.
          message: htmlSafe(
            [
              ...lines,
              i18n("legal_compliance.delete_uploads_modal.shared.warning"),
            ]
              .map((line) => escapeExpression(line))
              .join("<br>")
          ),
          confirmButtonLabel:
            "legal_compliance.delete_uploads_modal.shared.confirm",
        });
        if (confirmed) {
          await this.submit(true);
        }
        return;
      }
      popupAjaxError(error);
    } finally {
      this.deleting = false;
    }
  }

  shortenSha1(sha1) {
    if (!sha1 || sha1.length < 9) {
      return sha1;
    }
    return `${sha1.slice(0, 6)}..${sha1.slice(-5)}`;
  }

  shortenFilename(filename) {
    if (!filename || filename.length <= 30) {
      return filename;
    }

    let lastDotIndex = filename.lastIndexOf(".");
    if (lastDotIndex === -1 || lastDotIndex < filename.length - 6) {
      // No extension, or extension very long (failsafe)
      return `${filename.slice(0, 27)}…`;
    }

    let extension = filename.slice(lastDotIndex);
    let basename = filename.slice(0, 27 - extension.length);

    return `${basename}…${extension}`;
  }

  <template>
    <DModal
      @title={{i18n "legal_compliance.delete_uploads_modal.title"}}
      @closeModal={{@closeModal}}
      class="delete-uploads-modal"
    >
      <:body>
        {{#if this.purgeUrls}}
          <p>{{i18n "legal_compliance.delete_uploads_modal.purge.intro"}}</p>
          <textarea
            class="purge-urls"
            readonly
            rows="8"
            value={{this.purgeText}}
          ></textarea>
        {{/if}}
        {{#if this.rows.length}}
          <table class="uploads-table">
            <thead>
              <tr>
                <th></th>
                <th>{{i18n
                    "legal_compliance.delete_uploads_modal.table.filename"
                  }}</th>
                <th>{{i18n "legal_compliance.delete_uploads_modal.table.sha1"}}</th>
                <th>{{i18n
                    "legal_compliance.delete_uploads_modal.table.source"
                  }}</th>
                <th>{{i18n
                    "legal_compliance.delete_uploads_modal.table.other_references"
                  }}</th>
                <th>{{i18n "legal_compliance.delete_uploads_modal.table.url"}}</th>
              </tr>
            </thead>
            <tbody>
              {{#each this.rows as |upload|}}
                <tr class={{if upload.missing "missing-upload"}}>
                  <td>
                    {{#unless upload.missing}}
                      <input
                        type="checkbox"
                        checked={{upload.checked}}
                        {{on "change" (fn this.toggleUploadSelection upload.id)}}
                      />
                    {{/unless}}
                  </td>
                  <td class="pre">
                    {{#if upload.missing}}
                      {{i18n "legal_compliance.delete_uploads_modal.missing"}}
                    {{else}}
                      {{upload.shortFilename}}
                    {{/if}}
                  </td>
                  <td class="pre" title={{upload.sha1}}>{{upload.shortSha1}}</td>
                  <td>{{upload.source}}</td>
                  <td class={{if upload.other_references "shared-upload"}}>
                    {{#unless upload.missing}}
                      {{upload.other_references}}
                      {{#each upload.other_post_urls as |postUrl|}}
                        <a href={{postUrl}} target="_blank" rel="noopener noreferrer">#</a>
                      {{/each}}
                    {{/unless}}
                  </td>
                  <td>
                    {{#if upload.url}}
                      <a
                        href={{upload.url}}
                        target="_blank"
                        rel="noopener noreferrer"
                      >{{i18n
                          "legal_compliance.delete_uploads_modal.table.view"
                        }}</a>
                    {{/if}}
                  </td>
                </tr>
              {{/each}}
            </tbody>
          </table>
        {{else if this.loaded}}
          {{#unless this.hiddenWidelyUsed}}
            <p>{{i18n "legal_compliance.delete_uploads_modal.none"}}</p>
          {{/unless}}
        {{/if}}
        {{#if this.hiddenWidelyUsed}}
          <p class="hidden-widely-used">{{i18n
              "legal_compliance.delete_uploads_modal.hidden_widely_used"
              count=this.hiddenWidelyUsed
              max=this.maxUploadReferences
            }}</p>
        {{/if}}
      </:body>
      <:footer>
        <DButton
          @action={{this.deleteSelectedUploads}}
          class="btn-primary btn-warn"
          @label="legal_compliance.delete_uploads_modal.confirm_button.label"
          @disabled={{this.hasNoSelectedUploads}}
        />
        <DButton
          @action={{@closeModal}}
          class="btn-primary btn-danger"
          @label="legal_compliance.delete_uploads_modal.cancel_button.label"
        />
      </:footer>
    </DModal>
  </template>
}
