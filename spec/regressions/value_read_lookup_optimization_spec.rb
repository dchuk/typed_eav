# frozen_string_literal: true

require "spec_helper"

# Value#value should resolve its association once per read while still
# dispatching every call through the currently loaded field object.
RSpec.describe "Value read lookup", type: :model do
  it "reads the field once and passes the original Value to the codec" do
    value_record = TypedEAV::Value.new
    field = instance_double(TypedEAV::Field::Base)

    allow(value_record).to receive(:field).and_return(field)
    allow(field).to receive(:read_value) do |record|
      expect(record).to equal(value_record)
      :decoded
    end

    expect(value_record.value).to eq(:decoded)
    expect(value_record).to have_received(:field).once
  end

  it "observes a replacement of the loaded field on the next read" do
    value_record = TypedEAV::Value.new
    first_field = instance_double(TypedEAV::Field::Base, read_value: :first)
    second_field = instance_double(TypedEAV::Field::Base, read_value: :second)
    association = value_record.association(:field)

    association.target = first_field
    expect(value_record.value).to eq(:first)

    association.target = second_field
    expect(value_record.value).to eq(:second)
  end

  it "returns nil when the value is orphaned" do
    value_record = TypedEAV::Value.new
    allow(value_record).to receive(:field).and_return(nil)

    expect(value_record.value).to be_nil
  end
end
