# frozen_string_literal: true

require "spec_helper"

# A name-keyed whole-record assignment should hydrate only the definitions
# named by the input. Existing-value handling remains delegated to the normal
# nested-attributes path so duplicate rows, callbacks, and custom setters keep
# their established behavior.
RSpec.describe "whole-record assignment definition lookup", type: :model do
  def field_selects(&block)
    queries = []
    callback = lambda do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"

      queries << payload if payload[:sql].match?(/SELECT.*FROM\s+"typed_eav_fields"/i)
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

  let!(:target_field) { create(:text_field, name: "target", entity_type: "Contact", scope: "tenant_1") }
  let!(:unused_fields) do
    5.times.map do |index|
      create(:text_field, name: "unused_#{index}", entity_type: "Contact", scope: "tenant_1")
    end
  end
  let!(:contact) { create(:contact, tenant_id: "tenant_1") }

  before { unused_fields }

  it "hydrates only definitions requested by the assignment" do
    queries = nil
    instantiated = field_instantiations do
      queries = field_selects do
        contact.typed_eav_attributes = [{ name: "target", value: "value" }]
      end
    end

    expect(queries).to have_attributes(size: 1)
    expect(instantiated).to eq(1)
    expect(contact.typed_values.first.field_id).to eq(target_field.id)
  end

  it "keeps duplicate names and ignores unknown names" do
    contact.typed_eav_attributes = [
      { name: "target", value: "first" },
      { name: "missing", value: "ignored" },
      { name: "target", value: "second" },
    ]

    expect(contact.typed_values.map(&:value)).to eq(%w[first second])
    expect(contact.typed_values.map(&:field_id)).to all(eq(target_field.id))
  end

  it "keeps partition collision precedence for the requested name" do
    global = create(:text_field, name: "status", entity_type: "Contact")
    scoped = create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_1")

    contact.typed_eav_attributes = [{ name: "status", value: "scoped" }]

    expect(contact.typed_values.first.field_id).to eq(scoped.id)
    expect(contact.typed_values.first.field_id).not_to eq(global.id)
  end
end
