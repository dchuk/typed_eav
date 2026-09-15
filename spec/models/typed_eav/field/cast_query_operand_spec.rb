# frozen_string_literal: true

# The filename is a public task artifact; its examples cover the shared seam.
# rubocop:disable RSpec/SpecFilePathFormat

require "spec_helper"

RSpec.describe TypedEAV::Field::TypedStorage do
  let(:integer_field) { build(:integer_field, name: "query_integer") }

  it "uses write casting for scalar operands and rejects invalid values" do
    expect(integer_field.cast_query_operand(:eq, "12")).to eq(12)
    expect { integer_field.cast_query_operand(:eq, 3.7) }.to raise_error(ArgumentError, /Invalid/)
  end

  it "requires exactly two between bounds and casts each endpoint" do
    expect(integer_field.cast_query_operand(:between, %w[1 4])).to eq(1..4)
    expect { integer_field.cast_query_operand(:between, [1, 2, 3]) }.to raise_error(ArgumentError, /between/)
  end

  %i[integer_field decimal_field currency_field].each do |factory|
    context "with #{factory}" do
      let(:field) { build(factory) }

      it "preserves exclusive bounds while casting endpoints" do
        expect(field.cast_query_operand(:between, "1"..."4")).to eq(1...4)
        expect(field.cast_query_operand(:between, ..."4")).to eq(...4)
      end

      it "accepts inclusive arrays and open-ended ranges" do
        expect(field.cast_query_operand(:between, %w[1 4])).to eq(1..4)
        expect(field.cast_query_operand(:between, .."4")).to eq(..4)
        expect(field.cast_query_operand(:between, "1"..)).to eq(1..)
      end

      it "rejects invalid endpoints and malformed bounds" do
        expect { field.cast_query_operand(:between, %w[bad 4]) }.to raise_error(ArgumentError, /Invalid/)
        expect { field.cast_query_operand(:between, %w[1 bad]) }.to raise_error(ArgumentError, /Invalid/)
        expect { field.cast_query_operand(:between, [1]) }.to raise_error(ArgumentError, /between/)
        expect { field.cast_query_operand(:between, [1, 2, 3]) }.to raise_error(ArgumentError, /between/)
        expect { field.cast_query_operand(:between, 4) }.to raise_error(ArgumentError, /between/)
      end
    end
  end

  it "normalizes array operands through the field caster" do
    field = build(:integer_array_field, name: "query_integer_array")

    expect(field.cast_query_operand(:any_eq, "4")).to eq(4)
    expect(field.cast_query_operand(:all_eq, %w[4 5])).to eq([4, 5])
    expect { field.cast_query_operand(:all_eq, "4") }.to raise_error(ArgumentError, /all_eq/)
  end
end

# rubocop:enable RSpec/SpecFilePathFormat
