# frozen_string_literal: true

require "spec_helper"

# Regression coverage for BulkRead's database hydration path. DefinitionBatch
# already instantiates the visible Field rows, so Value hydration should reuse
# those instances instead of loading the same rows again through
# `includes(:field)`. Rows tied to shadowed or stale definitions still need a
# narrow fallback lookup so the existing collision and orphan behavior stays
# intact.
RSpec.describe "BulkRead definition hydration", type: :model do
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

  def table_queries(payloads, table)
    payloads.select { |payload| payload[:sql].include?(table) }
  end

  describe "visible fields across partition tuples" do
    let!(:label_t1) { create(:text_field, name: "label", entity_type: "Contact", scope: "t1") }
    let!(:label_t2) { create(:text_field, name: "label", entity_type: "Contact", scope: "t2") }
    let!(:contact_t1) { create(:contact, tenant_id: "t1") }
    let!(:contact_t2) { create(:contact, tenant_id: "t2") }

    before do
      TypedEAV::Value.create!(entity: contact_t1, field: label_t1, value: "one")
      TypedEAV::Value.create!(entity: contact_t2, field: label_t2, value: "two")
    end

    it "reuses DefinitionBatch fields without a second field hydration query" do
      queries = sql_payloads do
        expect(Contact.typed_eav_hash_for([contact_t1, contact_t2])).to eq(
          contact_t1.id => { "label" => "one" },
          contact_t2.id => { "label" => "two" },
        )
      end

      expect(queries.size).to eq(2)
      expect(table_queries(queries, "typed_eav_values").size).to eq(1)

      definition_queries = table_queries(queries, "typed_eav_fields")
      expect(definition_queries.size).to eq(1)
      expect(definition_queries.first[:sql]).to include("jsonb_to_recordset")
    end
  end

  describe "shadowed definitions" do
    let!(:global_status) { create(:text_field, name: "status", entity_type: "Contact", scope: nil) }
    let!(:scoped_status) { create(:text_field, name: "status", entity_type: "Contact", scope: "t1") }
    let!(:contact) { create(:contact, tenant_id: "t1") }

    before do
      TypedEAV::Value.create!(entity: contact, field: scoped_status, value: "scoped")

      # Keep a stale row on the shadowed global definition. The row is outside
      # the winner map but remains part of the all-fields Value query.
      stale_global = TypedEAV::Value.new(entity: contact, field: global_status)
      stale_global.value = "global"
      stale_global.save!(validate: false)
    end

    it "keeps collision precedence while resolving the shadowed field once" do
      queries = sql_payloads do
        expect(Contact.typed_eav_hash_for([contact])).to eq(
          contact.id => { "status" => "scoped" },
        )
      end

      expect(queries.size).to eq(3)
      expect(table_queries(queries, "typed_eav_values").size).to eq(1)
      expect(table_queries(queries, "typed_eav_fields").size).to eq(2)
    end
  end

  describe "orphan values" do
    let!(:field) { create(:text_field, name: "stale", entity_type: "Contact", scope: "t1") }
    let!(:contact) { create(:contact, tenant_id: "t1") }

    before do
      TypedEAV::Value.create!(entity: contact, field: field, value: "orphaned")
      TypedEAV::Field::Base.where(id: field.id).delete_all
    end

    it "skips an orphan without issuing a fallback field query" do
      queries = sql_payloads do
        expect(Contact.typed_eav_hash_for([contact])).to eq(contact.id => {})
      end

      expect(queries.size).to eq(2)
      expect(table_queries(queries, "typed_eav_values").size).to eq(1)
      expect(table_queries(queries, "typed_eav_fields").size).to eq(1)
    end
  end

  describe "preloaded custom value dispatch" do
    let!(:price_field) { create(:currency_field, name: "price", entity_type: "Contact", scope: "t1") }
    let!(:alice) { create(:contact, tenant_id: "t1") }
    let!(:bob) { create(:contact, tenant_id: "t1") }

    before do
      [alice, bob].each do |record|
        TypedEAV::Value.create!(
          entity: record,
          field: price_field,
          value: { amount: "12.50", currency: "USD" },
        )
      end
    end

    it "looks up each preloaded field once per projection and preserves custom decoding" do
      records = Contact.includes(typed_values: :field)
                       .where(id: [alice.id, bob.id])
                       .order(:id)
                       .to_a
      values = records.flat_map { |record| record.association(:typed_values).target }
      values.each { |value| allow(value).to receive(:field).and_call_original }

      result = Contact.typed_eav_hash_for(records, fields: [:price], source: :preloaded)

      expect(result).to eq(
        alice.id => { "price" => { amount: BigDecimal("12.50"), currency: "USD" } },
        bob.id => { "price" => { amount: BigDecimal("12.50"), currency: "USD" } },
      )
      expect(values).to all(have_received(:field).exactly(2).times)
    end
  end
end
