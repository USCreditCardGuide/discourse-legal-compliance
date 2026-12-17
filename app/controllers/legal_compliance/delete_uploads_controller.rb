# frozen_string_literal: true

module LegalCompliance
  class DeleteUploadsController < ::ApplicationController
    requires_plugin LegalCompliance::PLUGIN_NAME

    before_action :ensure_staff
    before_action :find_post

    # upload://<base62> and /uploads/short-url/<base62>
    SHORT_URL_REGEX = %r{(?:upload://|/uploads/short-url/)([a-zA-Z0-9]+)}
    # .../original/4X/e/c/a/<sha1>.png and .../optimized/4X/e/c/a/<sha1>_2_690x419.png
    LONG_URL_REGEX = %r{/(?:original|optimized)/\d+X/(?:\h/)*(\h{40})}
    OTHER_POSTS_SAMPLE = 5

    def index
      rows = candidates.map { |candidate| serialize(candidate) }
      render json: {
               uploads: rows,
               hidden_widely_used: @hidden_widely_used,
               max_upload_references: max_references,
             }
    end

    def destroy
      upload_ids = Array(params[:upload_ids]).map(&:to_i).uniq
      raise Discourse::InvalidParameters.new(:upload_ids) if upload_ids.empty?

      deletable = candidates.select { |candidate| candidate[:upload] }.index_by { |c| c[:upload].id }
      if (upload_ids - deletable.keys).present?
        raise Discourse::InvalidParameters.new(:upload_ids)
      end

      selected = upload_ids.map { |id| deletable[id] }
      shared = selected.select { |candidate| candidate[:other_references] > 0 }
      if shared.present? && !ActiveModel::Type::Boolean.new.cast(params[:confirm_shared])
        return(
          render json: {
                   error_type: "shared_uploads",
                   shared_uploads: shared.map { |candidate| serialize(candidate) },
                 },
                 status: :conflict
        )
      end

      removed = []
      purge_urls = []
      selected.each do |candidate|
        upload = candidate[:upload]
        urls = cdn_urls(upload)
        Upload.transaction do
          StaffActionLogger.new(current_user).log_custom(
            "delete_upload",
            post_id: @post.id,
            upload_id: upload.id,
            sha1: upload.sha1,
            original_filename: upload.original_filename,
            other_references: candidate[:other_references],
          )
          # Upload#destroy would load and destroy every reference one by one.
          UploadReference.where(upload_id: upload.id).delete_all
          upload.destroy!
        end
        removed << upload.id
        purge_urls.concat(urls)
      end

      render json: { success: true, removed_uploads: removed, purge_urls: purge_urls.uniq }
    end

    private

    def find_post
      # Staff may need to remove uploads from posts or topics that were already deleted.
      @post = Post.with_deleted.find_by(id: params[:post_id])
      raise Discourse::NotFound unless @post
    end

    # Every upload the post links to now or linked to in an earlier revision.
    def candidates
      @candidates ||=
        begin
          current_ids = UploadReference.where(target_type: "Post", target_id: @post.id).pluck(:upload_id)
          current_sha1s = sha1s_in([@post.raw, @post.cooked])
          history_sha1s =
            PostRevision
              .where(post_id: @post.id)
              .order(:number)
              .flat_map { |revision| sha1s_in(strings_in(revision.modifications)) }
              .uniq

          uploads =
            Upload
              .by_users
              .where(id: current_ids)
              .or(Upload.by_users.where(sha1: current_sha1s | history_sha1s))
              .order(:id)
              .to_a
          # Never offer uploads used all over the site, such as shared reaction images.
          known = uploads.map(&:sha1)
          total_counts = total_reference_counts(uploads.map(&:id))
          widely_used, uploads = uploads.partition { |upload| widely_used?(total_counts[upload.id]) }
          @hidden_widely_used = widely_used.size

          other_counts = other_reference_counts(uploads.map(&:id))
          other_posts = other_post_ids(uploads.map(&:id))

          found =
            uploads.map do |upload|
              {
                upload: upload,
                sha1: upload.sha1,
                in_current_version:
                  current_ids.include?(upload.id) || current_sha1s.include?(upload.sha1),
                in_history: history_sha1s.include?(upload.sha1),
                other_references: other_counts[upload.id] || 0,
                other_post_ids: other_posts[upload.id] || [],
              }
            end

          # Files that are already gone from the database (for example removed by the
          # orphan upload cleanup) can still be cached by a CDN, so list them too.
          missing =
            ((current_sha1s | history_sha1s) - known).map do |sha1|
              {
                upload: nil,
                sha1: sha1,
                in_current_version: current_sha1s.include?(sha1),
                in_history: history_sha1s.include?(sha1),
              }
            end

          found + missing
        end
    end

    def sha1s_in(texts)
      texts
        .compact
        .flat_map do |text|
          text.scan(LONG_URL_REGEX).flatten.map(&:downcase) +
            text
              .scan(SHORT_URL_REGEX)
              .flatten
              .filter_map { |encoded| Upload.sha1_from_base62_encoded(encoded) }
        end
        .uniq
    end

    def strings_in(value)
      case value
      when String
        [value]
      when Hash
        value.values.flat_map { |item| strings_in(item) }
      when Array
        value.flat_map { |item| strings_in(item) }
      else
        []
      end
    end

    def others_scope(upload_ids)
      UploadReference.where(upload_id: upload_ids).where.not(target_type: "Post", target_id: @post.id)
    end

    def max_references
      SiteSetting.legal_compliance_max_upload_references
    end

    def widely_used?(total)
      max_references > 0 && total.to_i > max_references
    end

    def total_reference_counts(upload_ids)
      return {} if upload_ids.empty?
      UploadReference.where(upload_id: upload_ids).group(:upload_id).count
    end

    def other_reference_counts(upload_ids)
      return {} if upload_ids.empty?
      others_scope(upload_ids).group(:upload_id).count
    end

    def other_post_ids(upload_ids)
      return {} if upload_ids.empty?
      result = Hash.new { |hash, key| hash[key] = [] }
      upload_ids.each do |upload_id|
        result[upload_id] = others_scope(upload_id)
          .where(target_type: "Post")
          .order(:target_id)
          .limit(OTHER_POSTS_SAMPLE)
          .pluck(:target_id)
      end
      result
    end

    def serialize(candidate)
      upload = candidate[:upload]
      if upload
        {
          id: upload.id,
          original_filename: upload.original_filename,
          sha1: upload.sha1,
          url: UrlHelper.absolute(upload.short_path),
          in_current_version: candidate[:in_current_version],
          in_history: candidate[:in_history],
          other_references: candidate[:other_references],
          other_post_urls: candidate[:other_post_ids].map { |id| "#{Discourse.base_path}/p/#{id}" },
        }
      else
        {
          id: nil,
          sha1: candidate[:sha1],
          missing: true,
          in_current_version: candidate[:in_current_version],
          in_history: candidate[:in_history],
        }
      end
    end

    def cdn_urls(upload)
      ([upload.url] + upload.optimized_images.map(&:url)).compact_blank.map do |url|
        absolute = Discourse.store.cdn_url(url)
        absolute = "#{Discourse.base_protocol}:#{absolute}" if absolute.start_with?("//")
        UrlHelper.absolute(absolute)
      end
    end
  end
end
