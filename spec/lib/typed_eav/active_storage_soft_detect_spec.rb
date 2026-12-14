# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "spec_helper"

# Phase 5 plan 03 Gating Decision 1: lazy soft-detect.
#
# The gem does NOT add `add_dependency "activestorage"` to its gemspec.
# Apps that don't use Image/File field types pay zero overhead AND don't
# need to pull Active Storage into their bundle. Mirrors the
# `acts_as_tenant` precedent (Config::DEFAULT_SCOPE_RESOLVER, lib/typed_eav/
# config.rb lines 49-53).
#
# This file covers BOTH branches of the soft-detect:
#   1. Loaded path: the dummy app loads Active Storage via
#      `require "rails/all"` (spec/dummy/config/environment.rb), so the
#      engine's to_prepare block ran register_attachment_associations!
#      and TypedEAV::Value#attachment is registered. Field::Image#cast
#      and Field::File#cast accept signed_id strings without raising.
#   2. Unloaded path: simulated via RSpec's `hide_const` (genuine
#      constant removal — `defined?(::ActiveStorage::Blob)` returns nil
#      while hidden). Field::Image#cast and Field::File#cast raise
#      NotImplementedError with an actionable message.
#
# `hide_const` is the right tool here. `stub_const("ActiveStorage::Blob", nil)`
# would replace the constant with nil, but `defined?(::ActiveStorage::Blob)`
# would still return "constant" (the constant exists, its value is just
# nil). Only `hide_const` makes `defined?` return nil — exactly the
# state the gem's runtime guard expects when AS is genuinely absent.
# rubocop:disable RSpec/SpecFilePathFormat, RSpec/DescribeMethod -- describe
# target is a topical soft-detect surface (spans Engine seam + Field::Image
# + Field::File + TypedEAV::Value); the second argument is a phase-prose
# descriptor, not a method name.
RSpec.describe TypedEAV::Engine, "Active Storage soft-detect (Phase 5 plan 03)" do
  # rubocop:enable RSpec/SpecFilePathFormat, RSpec/DescribeMethod
  describe "loaded path (dummy app loads Active Storage)" do
    it "registers has_one_attached :attachment on TypedEAV::Value" do
      reflection = TypedEAV::Value.reflect_on_attachment(:attachment)
      expect(reflection).not_to be_nil
      expect(reflection.macro).to eq(:has_one_attached)
    end

    it "Field::Image#cast accepts a signed_id String without raising" do
      field = TypedEAV::Field::Image.new(name: "as_loaded_img", entity_type: "Contact")
      expect(field.cast("some_signed_id_str")).to eq(["some_signed_id_str", false])
    end

    it "Field::File#cast accepts a signed_id String without raising" do
      field = TypedEAV::Field::File.new(name: "as_loaded_file", entity_type: "Contact")
      expect(field.cast("some_signed_id_str")).to eq(["some_signed_id_str", false])
    end

    it "Field::Image#validate_typed_value validates against the loaded Blob class" do
      blob = ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new("img"),
        filename: "i.png",
        content_type: "image/png",
      )
      field = TypedEAV::Field::Image.new(name: "loaded_img_validate", entity_type: "Contact")
      record = TypedEAV::Value.new
      field.validate_typed_value(record, blob.signed_id)
      expect(record.errors[:value]).to be_empty
    end
  end

  describe "unloaded path (simulated via hide_const)" do
    it "Field::Image#cast raises NotImplementedError when ActiveStorage::Blob is undefined" do
      hide_const("ActiveStorage::Blob")
      # Sanity check: the gem-wide soft-detect uses `defined?(::ConstantName)`
      # idiom — pinning to top-level namespace is intentional. The cop's
      # redundant-base flag is a false positive in this `defined?` context.
      expect(defined?(::ActiveStorage::Blob)).to be_nil # rubocop:disable Style/RedundantConstantBase -- pinning to top-level namespace inside `defined?` matches the gem's soft-detect idiom
      field = TypedEAV::Field::Image.new(name: "unloaded_img", entity_type: "Contact")
      expect { field.cast("anything") }.to raise_error(
        NotImplementedError,
        /TypedEAV::Field::Image requires Active Storage/,
      )
    end

    it "Field::File#cast raises NotImplementedError when ActiveStorage::Blob is undefined" do
      hide_const("ActiveStorage::Blob")
      field = TypedEAV::Field::File.new(name: "unloaded_file", entity_type: "Contact")
      expect { field.cast("anything") }.to raise_error(
        NotImplementedError,
        /TypedEAV::Field::File requires Active Storage/,
      )
    end

    it "Field::Image#validate_typed_value silently no-ops when ActiveStorage::Blob is undefined" do
      hide_const("ActiveStorage::Blob")
      field = TypedEAV::Field::Image.new(name: "unloaded_img_validate", entity_type: "Contact")
      record = TypedEAV::Value.new
      # validate_typed_value's own `defined?` guard prevents NameError on
      # the find_signed call. Errors stay empty — the cast layer is the
      # fail-fast surface; validate_typed_value is defensive.
      expect { field.validate_typed_value(record, "some_signed_id") }.not_to raise_error
      expect(record.errors[:value]).to be_empty
    end

    it "Field::Image still LOADS as a Ruby class when ActiveStorage::Blob is undefined" do
      # The class itself must remain inspectable — apps that never
      # touch Image/File should be able to query Field type metadata
      # without forcing AS into their bundle. The raise-on-call
      # contract ensures invocation fails, not class-load.
      hide_const("ActiveStorage::Blob")
      expect(TypedEAV::Field::Image.value_column).to eq(:string_value)
      expect(TypedEAV::Field::Image.supported_operators).to eq(%i[eq is_null is_not_null])
    end
  end

  describe ".register_attachment_associations! (testable seam)" do
    it "is idempotent — second call returns false (already registered)" do
      # First boot already ran the seam; calling again should short-
      # circuit on TypedEAV::Value.reflect_on_attachment(:attachment). The
      # return value is `false` whether the early-out reason is "AS unloaded"
      # or "already registered" — the contract is "safe to call multiple
      # times, no observable side effects after the first success."
      result = described_class.register_attachment_associations!
      expect(result).to be(false)
    end

    it "returns false when ActiveStorage::Blob is undefined (regardless of registration state)" do
      hide_const("ActiveStorage::Blob")
      result = described_class.register_attachment_associations!
      expect(result).to be(false)
    end

    it "re-registers :attachment on a fresh TypedEAV::Value class lacking the reflection" do
      reloaded_value = Class.new(TypedEAV::ApplicationRecord) do
        self.table_name = "typed_eav_values"
      end
      stub_const("TypedEAV::Value", reloaded_value)

      expect(reloaded_value.reflect_on_attachment(:attachment)).to be_nil
      expect(described_class.register_attachment_associations!).to be(true)
      expect(reloaded_value.reflect_on_attachment(:attachment)&.macro).to eq(:has_one_attached)
      expect(reloaded_value.reflect_on_association(:attachment_attachment)).not_to be_nil
      expect(described_class.register_attachment_associations!).to be(false)
    end

    it "returns false without registering on a fresh Value class when ActiveStorage::Blob is undefined" do
      reloaded_value = Class.new(TypedEAV::ApplicationRecord) do
        self.table_name = "typed_eav_values"
      end
      stub_const("TypedEAV::Value", reloaded_value)
      hide_const("ActiveStorage::Blob")

      expect(described_class.register_attachment_associations!).to be(false)
      expect(reloaded_value.reflect_on_attachment(:attachment)).to be_nil
    end
  end

  describe "Rails code reload (subprocess)" do
    def run_reload_probe(script)
      output, status = Open3.capture2e(
        { "RAILS_ENV" => "test" },
        RbConfig.ruby,
        "-rbundler/setup",
        "-e",
        script,
        chdir: TypedEAV::Engine.root.to_s,
      )
      raise "Reload probe failed (#{status.exitstatus}):\n#{output}" unless status.success?

      JSON.parse(output.lines.last)
    end

    let(:reload_with_active_storage_script) do
      <<~RUBY
        require "json"
        require "rails/all"
        require "typed_eav"

        class ReloadProbeApp < Rails::Application
          config.load_defaults Rails::VERSION::STRING.to_f
          config.eager_load = false
          config.enable_reloading = true
          config.root = File.expand_path("spec/dummy", Dir.pwd)
          config.active_storage.service = :test
        end

        ReloadProbeApp.initialize!

        original_value = TypedEAV::Value
        original_blob = ActiveStorage::Blob
        boot_save_callbacks = original_value._save_callbacks.to_a.size
        boot_commit_callbacks = original_value._commit_callbacks.to_a.size
        boot_idempotent = TypedEAV::Engine.register_attachment_associations!

        Rails.application.reloader.reload!

        reloaded_value = TypedEAV::Value
        reloaded_blob = ActiveStorage::Blob
        reloaded_idempotent = TypedEAV::Engine.register_attachment_associations!
        reloaded_instance = reloaded_value.new

        Rails.application.reloader.reload!
        reloaded_again = TypedEAV::Value

        puts JSON.generate(
          boot_attachment_macro: original_value.reflect_on_attachment(:attachment)&.macro&.to_s,
          boot_idempotent: boot_idempotent,
          value_reloaded: !reloaded_value.equal?(original_value),
          blob_reloaded: !reloaded_blob.equal?(original_blob),
          reloaded_attachment_macro: reloaded_value.reflect_on_attachment(:attachment)&.macro&.to_s,
          reloaded_attachment_association: !reloaded_value.reflect_on_association(:attachment_attachment).nil?,
          reloaded_blob_association: !reloaded_value.reflect_on_association(:attachment_blob).nil?,
          reloaded_attachment_proxy: reloaded_instance.attachment.is_a?(ActiveStorage::Attached::One),
          reloaded_attachment_unattached: !reloaded_instance.attachment.attached?,
          reloaded_idempotent: reloaded_idempotent,
          save_callbacks_stable: reloaded_value._save_callbacks.to_a.size == boot_save_callbacks,
          commit_callbacks_stable: reloaded_value._commit_callbacks.to_a.size == boot_commit_callbacks,
          second_reload_distinct: !reloaded_again.equal?(reloaded_value),
          second_reload_macro: reloaded_again.reflect_on_attachment(:attachment)&.macro&.to_s,
          second_reload_association: !reloaded_again.reflect_on_association(:attachment_attachment).nil?,
          second_reload_callbacks_stable: reloaded_again._save_callbacks.to_a.size == boot_save_callbacks &&
                                          reloaded_again._commit_callbacks.to_a.size == boot_commit_callbacks,
        )
      RUBY
    end

    let(:reload_without_active_storage_script) do
      <<~RUBY
        require "json"
        require "active_record/railtie"
        require "typed_eav"

        class NoActiveStorageReloadApp < Rails::Application
          config.load_defaults Rails::VERSION::STRING.to_f
          config.eager_load = false
          config.enable_reloading = true
          config.root = File.expand_path("spec/dummy", Dir.pwd)
        end

        NoActiveStorageReloadApp.initialize!

        original_value = TypedEAV::Value
        boot_defined = !defined?(::ActiveStorage::Blob).nil?
        boot_result = TypedEAV::Engine.register_attachment_associations!

        Rails.application.reloader.reload!

        reloaded_value = TypedEAV::Value
        reloaded_defined = !defined?(::ActiveStorage::Blob).nil?
        reloaded_result = TypedEAV::Engine.register_attachment_associations!

        puts JSON.generate(
          value_reloaded: !reloaded_value.equal?(original_value),
          boot_blob_defined: boot_defined,
          reloaded_blob_defined: reloaded_defined,
          boot_result: boot_result,
          reloaded_result: reloaded_result,
          active_storage_loaded: $LOADED_FEATURES.any? { |path| path.include?("active_storage") },
          responds_to_attachment: reloaded_value.new.respond_to?(:attachment),
        )
      RUBY
    end

    it "automatically re-registers :attachment on TypedEAV::Value across Rails.application.reloader.reload!" do
      result = run_reload_probe(reload_with_active_storage_script)

      expect(result).to eq(
        "boot_attachment_macro" => "has_one_attached",
        "boot_idempotent" => false,
        "value_reloaded" => true,
        "blob_reloaded" => true,
        "reloaded_attachment_macro" => "has_one_attached",
        "reloaded_attachment_association" => true,
        "reloaded_blob_association" => true,
        "reloaded_attachment_proxy" => true,
        "reloaded_attachment_unattached" => true,
        "reloaded_idempotent" => false,
        "save_callbacks_stable" => true,
        "commit_callbacks_stable" => true,
        "second_reload_distinct" => true,
        "second_reload_macro" => "has_one_attached",
        "second_reload_association" => true,
        "second_reload_callbacks_stable" => true,
      )
    end

    it "stays a no-op across boot and reload when Active Storage is not loaded" do
      result = run_reload_probe(reload_without_active_storage_script)

      expect(result).to eq(
        "value_reloaded" => true,
        "boot_blob_defined" => false,
        "reloaded_blob_defined" => false,
        "boot_result" => false,
        "reloaded_result" => false,
        "active_storage_loaded" => false,
        "responds_to_attachment" => false,
      )
    end
  end
end
