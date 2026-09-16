# frozen_string_literal: true

require "spec_helper"

# Assignment may invoke a custom field cast that replaces the Value's field
# association. The write must use the field that is current after casting.
RSpec.describe "Value assignment field lookup", type: :model do
  let!(:contact) { create(:contact) }
  let!(:source_field) { create(:integer_field, name: "assignment_source") }
  let!(:replacement_field) { create(:text_field, name: "assignment_replacement") }

  it "re-reads the field for write_value after custom cast replaces it" do
    value = TypedEAV::Value.new(entity: contact, field: source_field)
    allow(source_field).to receive(:cast) do |raw|
      value.field = replacement_field
      [raw.to_s, false]
    end
    allow(replacement_field).to receive(:write_value).and_call_original

    value.value = "42"

    expect(value.field).to equal(replacement_field)
    expect(value.string_value).to eq("42")
    expect(value.integer_value).to be_nil
    expect(replacement_field).to have_received(:write_value).with(value, "42")
  end
end
