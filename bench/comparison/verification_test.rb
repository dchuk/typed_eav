# frozen_string_literal: true

require "minitest/autorun"
require "active_record"
require "active_support/time"
require_relative "fixtures"
require_relative "verification"

class ComparisonVerificationTest < Minitest::Test
  class Checker
    include Comparison::Verification

    def initialize(fixtures)
      @fixtures = fixtures
    end
  end

  def setup
    @fixtures = Comparison::Fixtures.new(entity_count: 1_000, seed: 12345)
    @checker = Checker.new(@fixtures)
  end

  def test_changed_value_is_rejected
    attrs = @fixtures.values_for(1)
    row = { "id" => 1 }.merge(attrs)
    @checker.verify_observation!(nil, :read_one, { id: 1 }, row)
    row[@fixtures.field_names.first] = 999_999
    assert_raises(RuntimeError) { @checker.verify_observation!(nil, :read_one, { id: 1 }, row) }
  end

  def test_missing_and_null_are_different
    name = @fixtures.field_names.first
    id = (1..1_000).find { |number| @fixtures.state_for(number, 0) == :missing }
    row = { "id" => id }.merge(@fixtures.values_for(id)).merge(name => nil)
    assert_raises(RuntimeError) { @checker.verify_observation!(nil, :read_one, { id: id }, row) }
  end

  def test_decimal_range_is_numeric
    field = @fixtures.fields.find { |item| item.type == :decimal }
    spec = { name: field.name, op: :gte, value: BigDecimal("10") }
    refute @checker.send(:verify_filter_match?, { field.name => BigDecimal("9") }, spec)
    assert @checker.send(:verify_filter_match?, { field.name => BigDecimal("100") }, spec)
  end

  def test_silently_skipped_write_is_rejected
    id = 1
    row = { "id" => id }.merge(@fixtures.values_for(id))
    adapter = Object.new
    adapter.define_singleton_method(:read_page) { |_ids| [row] }
    args = { id: id, attrs: { @fixtures.field_names.first => 999_999 } }
    assert_raises(RuntimeError) { @checker.verify_observation!(adapter, :update!, args, id) }
  end
end
