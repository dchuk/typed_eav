# frozen_string_literal: true

require "spec_helper"

# The reduced-semantics writer must inspect the populated Errors collection,
# rather than trusting a custom valid? return value, before formatting a
# validation failure.
RSpec.describe "BulkUpsert validation errors", type: :model do
  let(:contact) { create(:contact) }
  let(:field) { create(:integer_field, name: "age") }

  before do
    contact
    field
  end

  it "raises the same validation error when valid? returns true with errors" do
    expected_errors = { value: ["is invalid"] }

    allow(TypedEAV::Value).to receive(:new).and_wrap_original do |original, *args, **kwargs|
      value = original.call(*args, **kwargs)
      allow(value).to receive(:valid?).and_wrap_original do |original_valid, *validation_args, **validation_kwargs|
        original_valid.call(*validation_args, **validation_kwargs)
        true
      end
      value
    end

    expect do
      Contact.bulk_upsert_typed_eav_values(
        [contact], { age: "bad" }, acknowledge_reduced_semantics: true
      )
    end.to raise_error(
      ArgumentError,
      "bulk_upsert validation failed for age: #{expected_errors.inspect}",
    )

    expect(TypedEAV::Value.where(entity_id: contact.id)).to be_empty
  end
end
