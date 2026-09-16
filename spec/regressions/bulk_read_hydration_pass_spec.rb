# frozen_string_literal: true

require "spec_helper"

# The common database hydration path should attach visible fields as it walks
# Value rows and revisit only stale ids that need the fallback lookup. Keep the
# mixed case here because an all-visible fixture cannot exercise both halves of
# that pass.
RSpec.describe "BulkRead hydration pass", type: :model do
  def sql_payloads(&block)
    payloads = []
    callback = lambda do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"
      next if %w[TRANSACTION CACHE].include?(payload[:name])

      payloads << payload
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    payloads
  end

  let!(:global_status) { create(:text_field, name: "status", entity_type: "Contact", scope: nil) }
  let!(:scoped_status) { create(:text_field, name: "status", entity_type: "Contact", scope: "t1") }
  let!(:orphan_field)  { create(:text_field, name: "orphan", entity_type: "Contact", scope: "t1") }
  let!(:contact)       { create(:contact, tenant_id: "t1") }

  before do
    TypedEAV::Value.create!(entity: contact, field: scoped_status, value: "scoped")
    TypedEAV::Value.create!(entity: contact, field: global_status, value: "global")
    TypedEAV::Value.create!(entity: contact, field: orphan_field, value: "orphan")
    TypedEAV::Field::Base.where(id: orphan_field.id).delete_all
  end

  it "keeps winner precedence while resolving stale and orphan rows together" do
    queries = sql_payloads do
      expect(Contact.typed_eav_hash_for([contact])).to eq(
        contact.id => { "status" => "scoped" },
      )
    end

    expect(queries.count { |payload| payload[:sql].include?("typed_eav_values") }).to eq(1)
    expect(queries.count { |payload| payload[:sql].include?("typed_eav_fields") }).to eq(2)
  end
end
