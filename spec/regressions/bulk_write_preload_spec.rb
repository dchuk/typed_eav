# frozen_string_literal: true

require "spec_helper"

# A transparent batch preload changes when each record observes the database.
# Keep the semantic writer lazy: an earlier host callback may update a later
# host through a fresh instance, and the later save must version that callback's
# value as its before-image.
RSpec.describe "BulkWrite association observation", :event_callbacks, :real_commits, type: :model do
  before do
    TypedEAV.registry.register("Contact", types: nil, versioned: true)
    TypedEAV.config.versioning = true
    TypedEAV::Versioning.register_if_enabled
  end

  after { TypedEAV.registry.register("Contact", types: nil, versioned: false) }

  def prepared_records
    age_field = create(:integer_field, name: "age", entity_type: "Contact", scope: "tenant_1")
    create(:text_field, name: "name", entity_type: "Contact", scope: "tenant_1")
    first = create(:contact, name: "first", tenant_id: "tenant_1")
    second = create(:contact, name: "second", tenant_id: "tenant_1")

    TypedEAV.with_scope("tenant_1") do
      TypedEAV::Value.create!(entity: first, field: age_field, value: 1)
      TypedEAV::Value.create!(entity: second, field: age_field, value: 1)
    end

    [Contact.find(first.id), Contact.find(second.id)]
  end

  it "loads a later record after an earlier callback updates it" do
    first, second = prepared_records

    # The bulk input holds fresh host instances whose typed_values
    # associations have not been loaded before the first record saves.
    callback = proc do |record|
      next unless record.id == first.id

      fresh_second = Contact.find(second.id)
      fresh_second.set_typed_eav_value("age", 9)
      fresh_second.save!
    end
    Contact.set_callback(:save, :after, callback)

    TypedEAV.with_scope("tenant_1") do
      Contact.bulk_set_typed_eav_values(
        [first, second],
        { "name" => "updated", "age" => 2 },
        version_grouping: :none,
      )
    end

    versions = TypedEAV::ValueVersion.where(entity_id: second.id, change_type: "update").order(:id)
    expect(versions.map { |version| version.before_value["integer_value"] }).to eq([1, 9])
    expect(second.reload.typed_eav_hash).to eq("name" => "updated", "age" => 2)
  ensure
    Contact.skip_callback(:save, :after, callback) if callback
  end
end
