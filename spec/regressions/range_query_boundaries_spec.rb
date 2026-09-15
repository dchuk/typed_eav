# frozen_string_literal: true

require "spec_helper"

RSpec.describe "range query boundaries", type: :model do
  {
    integer_field: [5, 10, 15],
    decimal_field: [BigDecimal("5.5"), BigDecimal("10.5"), BigDecimal("15.5")],
    currency_field: [BigDecimal("5.5"), BigDecimal("10.5"), BigDecimal("15.5")],
    date_field: [Date.new(2026, 1, 5), Date.new(2026, 1, 10), Date.new(2026, 1, 15)],
    datetime_field: [Time.utc(2026, 1, 5), Time.utc(2026, 1, 10), Time.utc(2026, 1, 15)],
  }.each do |factory, amounts|
    context "with #{factory}" do
      let(:field) { create(factory, name: "range_boundary") }
      let!(:rows) do
        amounts.map do |amount|
          value = factory == :currency_field ? { amount: amount, currency: "USD" } : amount
          TypedEAV::Value.create!(entity: create(:contact), field: field, value: value)
        end
      end

      def matches(bounds)
        TypedEAV::QueryBuilder.filter(field, :between, bounds).pluck(:id)
      end

      it "includes both endpoints of an inclusive range or array" do
        expect(matches(amounts[0]..amounts[1])).to contain_exactly(rows[0].id, rows[1].id)
        expect(matches(amounts.first(2))).to contain_exactly(rows[0].id, rows[1].id)
      end

      it "excludes the upper endpoint of an exclusive range" do
        expect(matches(amounts[0]...amounts[1])).to eq([rows[0].id])
      end

      it "preserves inclusive and exclusive beginless bounds" do
        expect(matches(..amounts[1])).to contain_exactly(rows[0].id, rows[1].id)
        expect(matches(...amounts[1])).to eq([rows[0].id])
      end

      it "accepts endless ranges" do
        expect(matches(amounts[1]..)).to contain_exactly(rows[1].id, rows[2].id)
      end

      it "distinguishes a single-point inclusive range from an empty exclusive range" do
        expect(matches(amounts[1]..amounts[1])).to eq([rows[1].id])
        expect(matches(amounts[1]...amounts[1])).to be_empty
      end
    end
  end
end
