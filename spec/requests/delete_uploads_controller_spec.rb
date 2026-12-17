# frozen_string_literal: true

require "rails_helper"

RSpec.describe LegalCompliance::DeleteUploadsController do
  fab!(:admin)
  fab!(:moderator)
  fab!(:user)
  fab!(:current_upload) { Fabricate(:upload, original_filename: "current.png") }
  fab!(:history_upload) { Fabricate(:upload, original_filename: "history.png") }
  fab!(:shared_upload) { Fabricate(:upload, original_filename: "shared.png") }
  fab!(:unrelated_upload) { Fabricate(:upload) }
  fab!(:topic) { Fabricate(:topic, user: admin) }
  fab!(:post) do
    Fabricate(
      :post,
      topic: topic,
      user: admin,
      raw: "Old version ![h|10x10](#{history_upload.short_url}) #{gone_url}",
    )
  end
  fab!(:other_post) { Fabricate(:post, raw: "Elsewhere ![s|10x10](#{shared_upload.short_url})") }

  let(:gone_sha1) { "ab" * 20 }

  def self.gone_url
    "https://cdn.example.com/original/4X/a/b/a/#{"ab" * 20}.png"
  end

  def gone_url
    self.class.gone_url
  end

  before do
    SiteSetting.discourse_legal_compliance_enabled = true
    PostRevisor.new(post).revise!(
      admin,
      {
        raw:
          "New version ![c|10x10](#{current_upload.short_url}) ![s|10x10](#{shared_upload.short_url})",
      },
      force_new_version: true,
    )
    UploadReference.ensure_exist!(upload_ids: [current_upload.id, shared_upload.id], target: post)
    UploadReference.ensure_exist!(upload_ids: [shared_upload.id], target: other_post)
  end

  def uploads_json
    response.parsed_body["uploads"]
  end

  describe "#index" do
    it "is staff only" do
      sign_in(user)
      get "/legal_compliance/delete_uploads/#{post.id}.json"
      expect(response.status).to eq(403)
    end

    it "lists current uploads, uploads that only appear in the edit history, and files already gone" do
      sign_in(moderator)
      get "/legal_compliance/delete_uploads/#{post.id}.json"
      expect(response.status).to eq(200)

      by_sha1 = uploads_json.index_by { |row| row["sha1"] }
      expect(by_sha1.keys).to contain_exactly(
        current_upload.sha1,
        history_upload.sha1,
        shared_upload.sha1,
        gone_sha1,
      )
      expect(by_sha1[current_upload.sha1]).to include(
        "id" => current_upload.id,
        "in_current_version" => true,
        "other_references" => 0,
      )
      expect(by_sha1[history_upload.sha1]).to include(
        "id" => history_upload.id,
        "in_current_version" => false,
        "in_history" => true,
      )
      expect(by_sha1[shared_upload.sha1]).to include(
        "other_references" => 1,
        "other_post_urls" => ["/p/#{other_post.id}"],
      )
      expect(by_sha1[gone_sha1]).to include("id" => nil, "missing" => true, "in_history" => true)
    end

    it "works for deleted posts in deleted topics" do
      PostDestroyer.new(admin, post).destroy
      expect(post.reload.deleted_at).to be_present
      expect(Topic.with_deleted.find(topic.id).deleted_at).to be_present

      sign_in(admin)
      get "/legal_compliance/delete_uploads/#{post.id}.json"
      expect(response.status).to eq(200)
      expect(uploads_json.pluck("sha1")).to include(history_upload.sha1, current_upload.sha1)
    end

    it "returns 404 for a post that does not exist" do
      sign_in(admin)
      get "/legal_compliance/delete_uploads/#{Post.maximum(:id).to_i + 100}.json"
      expect(response.status).to eq(404)
    end
  end

  describe "#destroy" do
    before { sign_in(admin) }

    it "deletes an upload that only appears in the edit history and logs it" do
      PostDestroyer.new(admin, post).destroy

      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [history_upload.id],
             }

      expect(response.status).to eq(200)
      expect(response.parsed_body["removed_uploads"]).to eq([history_upload.id])
      expect(response.parsed_body["purge_urls"]).to include(a_string_ending_with(history_upload.url))
      expect(Upload.exists?(history_upload.id)).to eq(false)

      log = UserHistory.where(custom_type: "delete_upload").last
      expect(log.acting_user_id).to eq(admin.id)
      expect(log.details).to include("upload_id: #{history_upload.id}")
      # post_id is a StaffActionLogger base attribute, stored in its own column.
      expect(log.post_id).to eq(post.id)
    end

    it "deletes a current upload and its references" do
      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [current_upload.id],
             }

      expect(response.status).to eq(200)
      expect(Upload.exists?(current_upload.id)).to eq(false)
      expect(UploadReference.where(upload_id: current_upload.id)).to be_empty
    end

    it "refuses uploads that this post never linked to" do
      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [unrelated_upload.id],
             }

      expect(response.status).to eq(400)
      expect(Upload.exists?(unrelated_upload.id)).to eq(true)
    end

    it "asks for confirmation before deleting an upload used elsewhere" do
      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [shared_upload.id, current_upload.id],
             }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error_type"]).to eq("shared_uploads")
      expect(response.parsed_body["shared_uploads"].pluck("id")).to eq([shared_upload.id])
      expect(Upload.exists?(shared_upload.id)).to eq(true)
      expect(Upload.exists?(current_upload.id)).to eq(true)
      expect(UserHistory.where(custom_type: "delete_upload")).to be_empty

      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [shared_upload.id, current_upload.id],
               confirm_shared: true,
             }

      expect(response.status).to eq(200)
      expect(Upload.exists?(shared_upload.id)).to eq(false)
      expect(UploadReference.where(upload_id: shared_upload.id)).to be_empty
    end

    it "requires upload ids" do
      delete "/legal_compliance/delete_uploads/#{post.id}.json"
      expect(response.status).to eq(400)
    end
  end

  describe "widely used uploads" do
    before { sign_in(admin) }

    def add_references(upload, count, offset)
      now = Time.zone.now
      UploadReference.insert_all(
        count.times.map do |i|
          {
            upload_id: upload.id,
            target_type: "Post",
            target_id: 2_000_000_000 + offset + i,
            created_at: now,
            updated_at: now,
          }
        end,
      )
    end

    def listed_sha1s
      get "/legal_compliance/delete_uploads/#{post.id}.json"
      expect(response.status).to eq(200)
      uploads_json.pluck("sha1")
    end

    it "hides uploads referenced in more than 100 places by default" do
      expect(SiteSetting.legal_compliance_max_upload_references).to eq(100)

      add_references(history_upload, 100, 0)
      expect(listed_sha1s).to include(history_upload.sha1)
      expect(response.parsed_body["hidden_widely_used"]).to eq(0)

      add_references(history_upload, 1, 100)
      expect(listed_sha1s).not_to include(history_upload.sha1)
      expect(response.parsed_body["hidden_widely_used"]).to eq(1)
      expect(response.parsed_body["max_upload_references"]).to eq(100)
    end

    it "refuses to delete a hidden upload even with confirmation" do
      SiteSetting.legal_compliance_max_upload_references = 1

      expect(listed_sha1s).to include(current_upload.sha1)
      expect(listed_sha1s).not_to include(shared_upload.sha1)

      delete "/legal_compliance/delete_uploads/#{post.id}.json",
             params: {
               upload_ids: [shared_upload.id],
               confirm_shared: true,
             }

      expect(response.status).to eq(400)
      expect(Upload.exists?(shared_upload.id)).to eq(true)
      expect(UserHistory.where(custom_type: "delete_upload")).to be_empty
    end

    it "has no limit when the setting is 0" do
      SiteSetting.legal_compliance_max_upload_references = 0
      add_references(history_upload, 150, 0)
      expect(listed_sha1s).to include(history_upload.sha1)
    end
  end
end
