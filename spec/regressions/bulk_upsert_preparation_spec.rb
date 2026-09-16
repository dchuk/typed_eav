# frozen_string_literal: true

require "spec_helper"

# BulkUpsert should hydrate only definitions named by the write request. The
# requested partition candidates still all load so global/scope precedence is
# unchanged.
RSpec.describe "BulkUpsert definition projection", type: :model do
  def field_instantiations(&block)
    events = []
    callback = lambda do |_, _, _, _, payload|
      events << payload if payload[:class_name].to_s.start_with?("TypedEAV::Field::")
    end

    ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record", &block)
    events.sum { |payload| payload[:record_count] }
  end

  let!(:scoped_status) { create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_1") }
  let!(:contact) { create(:contact, tenant_id: "tenant_1") }

  before do
    create(:text_field, name: "status", entity_type: "Contact")
    3.times do |index|
      create(:text_field, name: "unused_#{index}", entity_type: "Contact", scope: "tenant_1")
    end
  end

  it "hydrates only requested definitions while retaining collision precedence" do
    instantiated = field_instantiations do
      expect(
        Contact.bulk_upsert_typed_eav_values(
          [contact], { status: "scoped" }, acknowledge_reduced_semantics: true
        ),
      ).to eq(1)
    end

    expect(instantiated).to eq(2)
    expect(TypedEAV::Value.find_by!(entity_id: contact.id)).to have_attributes(field_id: scoped_status.id)
    expect(contact.reload.typed_eav_hash).to eq("status" => "scoped")
  end
end
