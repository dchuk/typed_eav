# frozen_string_literal: true

require "spec_helper"

# DefinitionBatch should only instantiate definitions named by a BulkRead
# projection. The visibility query still needs every partition candidate for a
# requested name so collision precedence remains unchanged.
RSpec.describe "BulkRead definition projection", type: :model do
  def field_queries(&block)
    queries = []
    callback = lambda do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"

      queries << payload if payload[:sql].match?(/SELECT.*typed_eav_fields/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    queries
  end

  def field_instantiations(&block)
    events = []
    callback = lambda do |_, _, _, _, payload|
      events << payload if payload[:class_name].to_s.start_with?("TypedEAV::Field::")
    end
    ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record", &block)
    events.sum { |payload| payload[:record_count] }
  end

  let!(:global_status) { create(:text_field, name: "status", entity_type: "Contact") }
  let!(:scoped_status) { create(:text_field, name: "status", entity_type: "Contact", scope: "t1") }
  let!(:unselected_fields) do
    3.times.map do |index|
      create(:text_field, name: "unused_#{index}", entity_type: "Contact", scope: "t1")
    end
  end
  let!(:contact) { create(:contact, tenant_id: "t1") }

  before do
    TypedEAV::Value.create!(entity: contact, field: global_status).tap do |value|
      value.value = "global"
      value.save!
    end
    TypedEAV::Value.create!(entity: contact, field: scoped_status).tap do |value|
      value.value = "scoped"
      value.save!
    end
    unselected_fields
  end

  it "loads only selected definitions while retaining collision precedence" do
    queries = nil
    instantiated = field_instantiations do
      queries = field_queries do
        expect(Contact.typed_eav_hash_for([contact], fields: [:status])).to eq(
          contact.id => { "status" => "scoped" },
        )
      end
    end

    expect(queries).to have_attributes(size: 1)
    expect(instantiated).to eq(2)
  end
end
