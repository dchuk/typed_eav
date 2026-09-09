# frozen_string_literal: true

require "spec_helper"

# FilterQuery feeds its entity-id relations only into IN / NOT IN membership
# predicates. Those predicates do not need DISTINCT, even when an all-scope
# union contains the same entity ID through multiple field definitions.
RSpec.describe "filter membership optimization", type: :model do
  let!(:global_status) { create(:text_field, name: "status", entity_type: "Contact") }
  let!(:scoped_status) { create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_1") }
  let!(:filled) { create(:contact, name: "Filled", tenant_id: "tenant_1") }
  let!(:with_null) { create(:contact, name: "With null", tenant_id: "tenant_1") }
  let!(:missing) { create(:contact, name: "Missing", tenant_id: "tenant_1") }

  before do
    [global_status, scoped_status].each do |field|
      TypedEAV::Value.create!(entity: filled, field: field, value: "active")
      TypedEAV::Value.create!(entity: with_null, field: field)
    end
  end

  it "omits DISTINCT for combined filters without duplicating hosts" do
    filters = [{ name: "status", op: :eq, value: "active" }, { name: "status", op: :is_not_null }]
    single_scope = Contact.where_typed_eav(*filters, scope: "tenant_1")
    all_scopes = TypedEAV.unscoped { Contact.where_typed_eav(*filters) }

    expect(single_scope.to_sql).not_to match(/DISTINCT/i)
    expect(all_scopes.to_sql).not_to match(/DISTINCT/i)
    expect(single_scope.to_a).to eq([filled])
    expect(all_scopes.to_a).to eq([filled])
  end

  it "retains DISTINCT for the existing single-filter query shape" do
    filter = { name: "status", op: :eq, value: "active" }
    scoped = Contact.where_typed_eav(filter, scope: "tenant_1")
    all_scopes = TypedEAV.unscoped { Contact.where_typed_eav(filter) }

    expect(scoped.to_sql).to match(/DISTINCT/i)
    expect(all_scopes.to_sql).to match(/DISTINCT/i)
    expect(scoped.to_a).to eq([filled])
    expect(all_scopes.to_a).to eq([filled])
  end

  it "preserves scoped and all-scope NULL and missing semantics" do
    scoped_result = Contact.where_typed_eav(
      { name: "status", op: :is_null },
      scope: "tenant_1",
      include_missing: true,
    ).to_a
    all_scopes_result = TypedEAV.unscoped do
      Contact.where_typed_eav(
        { name: "status", op: :is_null },
        include_missing: true,
      ).to_a
    end

    expect(scoped_result).to contain_exactly(with_null, missing)
    expect(all_scopes_result).to contain_exactly(with_null, missing)
  end

  it "keeps QueryBuilder.entity_ids distinct for its public contract" do
    ids = TypedEAV::QueryBuilder.entity_ids(scoped_status, :is_not_null, nil)

    expect(ids.to_sql).to match(/SELECT\s+DISTINCT/i)
    expect(Contact.where(id: ids).pluck(:id)).to eq([filled.id])
  end
end
