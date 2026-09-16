# frozen_string_literal: true

require "spec_helper"

# FilterQuery should materialize only definitions named by the normalized
# filters. Unknown names retain the full visible-field diagnostic, but that
# fallback must remain lazy and partition-aware.
RSpec.describe "filter definition projection", type: :model do
  def field_queries(&block)
    queries = []
    callback = lambda do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"

      queries << payload[:sql] if payload[:sql].match?(/SELECT.*FROM\s+"typed_eav_fields"/i)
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

  let!(:status_t1) { create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_1") }
  let!(:status_t2) { create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_2") }
  let!(:age_t1) { create(:integer_field, name: "age", entity_type: "Contact", scope: "tenant_1") }
  let!(:age_t2) { create(:integer_field, name: "age", entity_type: "Contact", scope: "tenant_2") }
  let!(:unselected_fields) do
    3.times.map do |index|
      create(:text_field, name: "unused_#{index}", entity_type: "Contact", scope: "tenant_1")
    end
  end
  let!(:contact_t1) { create(:contact, name: "Tenant one", tenant_id: "tenant_1") }
  let!(:contact_t2) { create(:contact, name: "Tenant two", tenant_id: "tenant_2") }

  before do
    [[contact_t1, status_t1, age_t1], [contact_t2, status_t2, age_t2]].each do |contact, status, age|
      TypedEAV::Value.create!(entity: contact, field: status, value: "active")
      TypedEAV::Value.create!(entity: contact, field: age, value: 30)
    end
    unselected_fields
  end

  it "loads requested names once while retaining all-scope partition candidates" do
    filters = {
      "0" => { n: "status", op: :eq, v: "active" },
      "1" => { name: "age", operator: :gteq, value: 20 },
    }
    queries = nil
    instantiated = field_instantiations do
      queries = field_queries do
        result = TypedEAV.unscoped { Contact.where_typed_eav(filters).to_a }
        expect(result).to contain_exactly(contact_t1, contact_t2)
      end
    end

    expect(queries).to have_attributes(size: 1)
    expect(queries.first).to match(/"name"/i)
    expect(instantiated).to eq(4)
  end

  it "defers the full available-name lookup until an unknown filter name" do
    queries = nil
    instantiated = field_instantiations do
      queries = field_queries do
        expect do
          Contact.where_typed_eav({ name: "missing", op: :eq, value: "value" }, scope: "tenant_1")
        end.to raise_error(ArgumentError) { |error|
          expect(error.message).to include("Available fields:")
          %w[status age unused_0 unused_1 unused_2].each do |name|
            expect(error.message).to include(name)
          end
        }
      end
    end

    expect(queries).to have_attributes(size: 2)
    expect(instantiated).to eq(5)
  end

  it "keeps the existing positive membership DISTINCT query-shape selection" do
    single_filter_sql = Contact.where_typed_eav(
      { name: "status", op: :eq, value: "active" },
      scope: "tenant_1",
    ).to_sql
    multiple_filter_sql = Contact.where_typed_eav(
      { name: "status", op: :eq, value: "active" },
      { name: "age", op: :gteq, value: 20 },
      scope: "tenant_1",
    ).to_sql

    expect(single_filter_sql).to match(/SELECT\s+DISTINCT/i)
    expect(multiple_filter_sql).not_to match(/SELECT\s+DISTINCT/i)
  end

  it "validates an orphan parent even when no filters are supplied" do
    expect do
      TypedEAV::FilterQuery.new(
        model: Contact,
        filters: [],
        scope: nil,
        parent_scope: "orphan",
      ).to_relation
    end.to raise_error(ArgumentError, /parent_scope cannot be set when scope is blank/)
  end

  it "reports an earlier unknown field before coercing a later invalid operator" do
    expect do
      Contact.where_typed_eav(
        { name: "missing", op: :eq, value: "value" },
        { name: "status", op: 123 },
        scope: "tenant_1",
      )
    end.to raise_error(ArgumentError, /Unknown typed field 'missing'/)
  end
end
