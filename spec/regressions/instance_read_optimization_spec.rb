# frozen_string_literal: true

require "spec_helper"

# Instance readers should reuse the Field objects already resolved for the
# record's partition. Cold reads keep their associations refreshable, while
# caller-owned loaded targets (including replacement fields) remain untouched.
RSpec.describe "instance read optimization", type: :model do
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

  it "reuses resolved fields for a cold hash read" do
    age_field = create(:integer_field, name: "age", entity_type: "Contact")
    note_field = create(:text_field, name: "note", entity_type: "Contact")
    contact = create(:contact)
    TypedEAV::Value.create!(entity: contact, field: age_field, value: 21)
    TypedEAV::Value.create!(entity: contact, field: note_field, value: "hello")
    contact.reload

    queries = sql_payloads do
      expect(contact.typed_eav_hash).to eq("age" => 21, "note" => "hello")
    end

    expect(table_queries(queries, "typed_eav_values").size).to eq(1)
    expect(table_queries(queries, "typed_eav_fields").size).to eq(1)
  end

  it "narrows a cold scalar read and does not fall back to a stale row" do
    global = create(:text_field, name: "status", entity_type: "Contact")
    scoped = create(:text_field, name: "status", entity_type: "Contact", scope: "tenant_1")
    contact = create(:contact, tenant_id: "tenant_1")
    TypedEAV::Value.create!(entity: contact, field: global, value: "stale")
    contact.reload

    queries = sql_payloads do
      expect(contact.typed_eav_value("status")).to be_nil
    end

    expect(table_queries(queries, "typed_eav_values").size).to eq(1)
    expect(table_queries(queries, "typed_eav_fields").size).to eq(1)
    expect(scoped).to be_persisted
  end

  it "keeps cold reads fresh without loading the typed_values association" do
    field = create(:text_field, name: "note", entity_type: "Contact")
    contact = create(:contact)
    value = TypedEAV::Value.create!(entity: contact, field: field, value: "before")
    contact.reload

    expect(contact.typed_values.loaded?).to be(false)
    expect(contact.typed_eav_value("note")).to eq("before")
    expect(contact.typed_eav_hash).to eq("note" => "before")
    expect(contact.typed_values.loaded?).to be(false)

    TypedEAV::Value.where(id: value.id).update_all(string_value: "after")

    expect(contact.typed_eav_value("note")).to eq("after")
    expect(contact.typed_eav_hash).to eq("note" => "after")
    expect(contact.typed_values.loaded?).to be(false)
  end

  it "preserves a loaded replacement field for custom decoding" do
    field = create(:text_field, name: "note", entity_type: "Contact")
    contact = create(:contact)
    TypedEAV::Value.create!(entity: contact, field: field, value: "stored")
    contact.reload

    value = contact.typed_values.load.first
    replacement = instance_double(
      TypedEAV::Field::Base,
      id: field.id + 100,
      name: "note",
      read_value: :decoded_by_replacement,
    )
    value.association(:field).target = replacement

    expect(contact.typed_eav_value("note")).to eq(:decoded_by_replacement)
    expect(contact.typed_eav_hash).to eq("note" => :decoded_by_replacement)
    expect(value.association(:field).target).to equal(replacement)
  end
end
