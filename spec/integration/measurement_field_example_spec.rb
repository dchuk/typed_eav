# frozen_string_literal: true

require "spec_helper"

RSpec.describe "documented measurement field" do
  let(:field) { Inventory::MeasurementField.create!(name: "mass", entity_type: "Contact") }
  let(:contact) { create(:contact) }

  before do
    # Execute the published classes so the recipe itself receives integration coverage.
    stub_const("Inventory", Module.new)
    guide = TypedEAV::Engine.root.join("docs/guides/measurement-fields.md")
    definitions, registration = guide.read.scan(/```ruby\n(.*?)\n```/m).first(2).flatten
    Object.class_eval(definitions, guide.to_s)
    allow(TypedEAV::Config).to receive(:field_types).and_return(TypedEAV::Config.field_types.dup)
    Object.class_eval(registration, guide.to_s)
  end

  def measurement(amount, unit: "kg")
    Inventory::Measurement.new(amount, unit: unit)
  end

  def write_mass(amount)
    entity = create(:contact)
    TypedEAV::Value.create!(entity: entity, field: field, value: amount)
    entity
  end

  def matching_mass(operator, operand)
    Contact.where_typed_eav({ name: :mass, op: operator, value: operand }, scope: nil)
  end

  it "registers the same type name used by schema export" do
    expect(TypedEAV::Config.field_class_for(field.field_type_name)).to eq(Inventory::MeasurementField)
  end

  it "stores canonical kilograms and reconstructs an immutable object after reload" do
    field
    contact.set_typed_eav_value(:mass, measurement("750", unit: "g"))
    contact.save!

    expect(contact.typed_values.sole.reload.decimal_value).to eq(BigDecimal("0.75"))
    result = contact.reload.typed_eav_value(:mass)
    expect(result).to eq(measurement("0.75"))
    expect(result).to be_frozen
    expect(contact.typed_eav_hash.fetch("mass")).to eq(result)
  end

  it "compares different units and preserves an exclusive upper endpoint" do
    lower = write_mass(measurement("500", unit: "g"))
    middle = write_mass(measurement("750", unit: "g"))
    upper = write_mass(measurement("1"))
    bounds = measurement("500", unit: "g")...measurement("1")

    expect(matching_mass(:eq, measurement("0.75"))).to contain_exactly(middle)
    expect(matching_mass(:between, bounds)).to contain_exactly(lower, middle)
    expect(matching_mass(:between, bounds.begin..bounds.end)).to contain_exactly(lower, middle, upper)
  end

  it "rejects invalid units on construction, assignment, queries, and defaults" do
    raw = { amount: "10", unit: "lb" }
    expect { measurement("10", unit: "lb") }.to raise_error(ArgumentError, "unit must be kg or g")

    value = TypedEAV::Value.new(entity: contact, field: field, value: raw)
    expect(value).not_to be_valid
    expect(value.errors.of_kind?(:value, :invalid)).to be(true)
    expect { matching_mass(:eq, raw).to_a }.to raise_error(ArgumentError, /Invalid .* query operand/)
    expect(field.update(default_value: raw)).to be(false)
    expect(field.errors[:default_value]).not_to be_empty
  end

  it "rejects malformed and non-finite amounts without treating them as missing" do
    ["nope", "NaN", "Infinity", { amount: "5" }].each do |raw|
      expect(field.cast(raw)).to eq([nil, true])
    end
  end

  it "round-trips JSON defaults and distinguishes omitted values from explicit nil" do
    field.update!(default_value: { amount: "500", unit: "g" })
    field.reload
    defaulted = TypedEAV::Value.create!(entity: contact, field: field)
    explicit_nil = TypedEAV::Value.create!(entity: create(:contact), field: field, value: nil)

    expect(field.default_value).to eq(BigDecimal("0.5"))
    expect(defaulted.reload.value).to eq(measurement("0.5"))
    expect(explicit_nil.reload.value).to be_nil
  end

  it "backfills defaults through the canonical scalar input contract" do
    field.update!(default_value: { "amount" => "500", "unit" => "g" })
    field.backfill_default!(relation: Contact.where(id: contact.id))

    expect(contact.reload.typed_eav_value(:mass)).to eq(measurement("0.5"))
  end

  it "treats nil and blank strings as missing and honors required fields" do
    [nil, "  "].each do |raw|
      expect(field.cast(raw)).to eq([nil, false])
    end
    field.update!(required: true)
    value = TypedEAV::Value.new(entity: contact, field: field, value: nil)

    expect(value).not_to be_valid
    expect(value.errors.of_kind?(:value, :blank)).to be(true)
    expect(value.errors.of_kind?(:value, :invalid)).to be(false)
  end

  it "returns raw kilogram primitives from scalar APIs" do
    write_mass(measurement("750", unit: "g"))
    write_mass("0.75")
    write_mass(1)

    expect(Contact.distinct_typed_eav_values(:mass, scope: nil)).to eq([BigDecimal("0.75"), BigDecimal("1")])
  end
end
