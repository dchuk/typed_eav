# frozen_string_literal: true

require "bigdecimal"
require "date"
require "digest"
require "json"
require "time"

# Deterministic logical data for the comparison harness.  The adapters all
# consume this object instead of generating their own rows so a result is
# comparable across storage layouts and across runs.
module Comparison
  class Fixtures
    TYPE_ORDER = %i[integer decimal boolean text date datetime integer_array json].freeze
    DEFAULT_FIELDS = 20
    DEFAULT_POPULATED_PERCENT = 70
    DEFAULT_EXPLICIT_NULL_PERCENT = 5
    EPOCH_DATE = Date.new(2020, 1, 1)
    EPOCH_TIME = Time.utc(2020, 1, 1)

    Field = Data.define(:index, :name, :type)
    Entity = Data.define(:id, :values)

    attr_reader :seed, :entity_count, :field_count, :populated_percent,
                :explicit_null_percent

    def initialize(entity_count:, field_count: DEFAULT_FIELDS, seed: 12_101,
                   populated_percent: DEFAULT_POPULATED_PERCENT,
                   explicit_null_percent: DEFAULT_EXPLICIT_NULL_PERCENT)
      @seed = Integer(seed)
      @entity_count = positive_integer(entity_count, :entity_count)
      @field_count = positive_integer(field_count, :field_count)
      @populated_percent = percentage(populated_percent, :populated_percent)
      @explicit_null_percent = percentage(explicit_null_percent, :explicit_null_percent)
      if @explicit_null_percent > @populated_percent
        raise ArgumentError, "explicit_null_percent cannot exceed populated_percent"
      end

      @fields = Array.new(@field_count) do |index|
        type = TYPE_ORDER.fetch(index % TYPE_ORDER.length)
        Field.new(index, format("field_%02d_%s", index, type), type)
      end.freeze
      @fields_by_name = @fields.to_h { |field| [field.name, field] }.freeze
    end

    def fields
      @fields
    end

    alias field_definitions fields

    def field_names
      @fields.map(&:name)
    end

    def field(name)
      @fields_by_name.fetch(name.to_s) do
        raise ArgumentError, "unknown benchmark field #{name.inspect}"
      end
    end

    def each_entity
      return enum_for(__method__) unless block_given?

      1.upto(@entity_count) do |id|
        yield Entity.new(id, values_for(id))
      end
    end

    alias each each_entity

    def entities
      each_entity.to_a
    end

    def entity(id)
      id = Integer(id)
      raise ArgumentError, "entity id outside fixture range: #{id}" unless id.between?(1, @entity_count)

      Entity.new(id, values_for(id))
    end

    # A missing field is absent from the values hash.  An explicit NULL is
    # represented by a present key whose value is nil.  This distinction is
    # the central correctness check for all three adapters.
    def values_for(id)
      id = Integer(id)
      @fields.each_with_object({}) do |field, values|
        state = state_for(id, field.index)
        next if state == :missing

        values[field.name] = state == :null ? nil : value_for(id, field)
      end
    end

    def state_for(id, field_index)
      score = mix(id, field_index) % 100
      return :missing if score >= @populated_percent
      return :null if score < @explicit_null_percent

      :value
    end

    def value_for(id, field_or_name)
      field = field_or_name.is_a?(Field) ? field_or_name : self.field(field_or_name)
      case field.type
      when :integer
        ((id * 17) + (field.index * 31)) % 1_001 - 500
      when :decimal
        cents = ((id * 13) + (field.index * 47)) % 100_001
        BigDecimal(cents.to_s) / 100
      when :boolean
        ((id + field.index + @seed) % 2).zero?
      when :text
        "label-%03d" % ((id * 7 + field.index * 11 + @seed) % 250)
      when :date
        EPOCH_DATE + ((id * 5 + field.index * 13 + @seed) % 730)
      when :datetime
        EPOCH_TIME + ((id * 97_531 + field.index * 17_003 + @seed) % (730 * 86_400))
      when :integer_array
        base = (id * 19 + field.index * 23 + @seed) % 50
        [base, base + 1, (base * 3) % 50]
      when :json
        {
          "rank" => (id * 29 + field.index * 7 + @seed) % 100,
          "active" => ((id + field.index) % 2).zero?,
          "label" => "group-%02d" % ((id + field.index + @seed) % 20),
        }
      else
        raise ArgumentError, "unsupported fixture type #{field.type.inspect}"
      end
    end

    def metadata
      {
        "seed" => @seed,
        "entity_count" => @entity_count,
        "field_count" => @field_count,
        "populated_percent" => @populated_percent,
        "explicit_null_percent" => @explicit_null_percent,
        "missing_is_absent_row" => true,
        "explicit_null_is_present_row" => true,
        "field_types" => @fields.to_h { |field| [field.name, field.type.to_s] },
        "counts" => validation.fetch("counts"),
      }
    end

    # Stable oracle used by the runner's load gate.  It includes state as
    # well as value, so a missing row and an explicit NULL cannot accidentally
    # compare equal.
    def expected_digest
      @expected_digest ||= Digest::SHA256.hexdigest(JSON.generate(canonical_cells))
    end

    def validation
      @validation ||= begin
        counts = {
          "missing" => 0,
          "null" => 0,
          "value" => 0,
          "rows" => 0,
        }
        per_field = {}
        @fields.each do |definition|
          field_counts = { "missing" => 0, "null" => 0, "value" => 0, "rows" => 0 }
          1.upto(@entity_count) do |id|
            state = state_for(id, definition.index).to_s
            field_counts[state] += 1
            counts[state] += 1
            next if state == "missing"

            counts["rows"] += 1
            field_counts["rows"] += 1
          end
          per_field[definition.name] = field_counts
        end
        {
          "counts" => counts,
          "per_field" => per_field,
          "populated_rows_percent" => (counts["rows"] * 100.0 / (@entity_count * @field_count)).round(4),
          "value_cells_percent" => (counts["value"] * 100.0 / (@entity_count * @field_count)).round(4),
        }
      end
    end

    # Workload arguments are generated from the same fixture oracle so every
    # adapter gets identical operations.  The runner may select a subset by
    # name; write specs are reset to the fixture baseline before measurement.
    def workload_specs
      integer = @fields.find { |field| field.type == :integer } || @fields.first
      decimal = @fields.find { |field| field.type == :decimal } || @fields.first
      boolean = @fields.find { |field| field.type == :boolean } || @fields.first
      text = @fields.find { |field| field.type == :text } || @fields.first
      date = @fields.find { |field| field.type == :date } || @fields.first
      datetime = @fields.find { |field| field.type == :datetime } || @fields.first
      integer_array = @fields.find { |field| field.type == :integer_array } || @fields.first
      json = @fields.find { |field| field.type == :json } || @fields.first
      probe_id = first_value_entity(integer)
      probe_value = value_for(probe_id, integer)
      scalar_probe = first_entity_with_values([integer, decimal, boolean, text, date, datetime, integer_array])
      write_id = first_entity_with_values([integer, decimal, boolean, text, date, datetime, integer_array, json])
      write_integer = value_for(write_id, integer)
      write_decimal = value_for(write_id, decimal)
      write_boolean = value_for(write_id, boolean)
      combined_fields = [integer, text, boolean]
      combined_id = first_entity_with_values(combined_fields)
      combined_values = combined_fields.to_h { |definition| [definition.name, value_for(combined_id, definition)] }
      [
        workload("read_one", :read_one, { id: probe_id, fields: [integer.name] }),
        workload("read_one_all", :read_one, { id: probe_id }),
        workload("read_one_selected", :read_one, { id: probe_id, fields: field_names.first(3) }),
        workload("read_page", :read_page, { ids: (1..[100, @entity_count].min).to_a }),
        workload("read_page_selected", :read_page, { ids: (1..[100, @entity_count].min).to_a, fields: field_names.first(3) }),
        workload("filter_integer_eq", :filter, { spec: { name: integer.name, op: :eq, value: probe_value } }),
        workload("filter_decimal_eq", :filter, { spec: { name: decimal.name, op: :eq, value: value_for(scalar_probe, decimal) } }),
        workload("filter_boolean_eq", :filter, { spec: { name: boolean.name, op: :eq, value: value_for(scalar_probe, boolean) } }),
        workload("filter_text_eq", :filter, { spec: { name: text.name, op: :eq, value: value_for(scalar_probe, text) } }),
        workload("filter_date_eq", :filter, { spec: { name: date.name, op: :eq, value: value_for(scalar_probe, date) } }),
        workload("filter_datetime_eq", :filter, { spec: { name: datetime.name, op: :eq, value: value_for(scalar_probe, datetime) } }),
        workload("filter_integer_range", :filter, { spec: { name: integer.name, op: :gte, value: 0 } }),
        workload("filter_decimal_range", :filter, { spec: { name: decimal.name, op: :gte, value: BigDecimal("500.00") } }),
        workload("filter_date_range", :filter, { spec: { name: date.name, op: :gte, value: value_for(first_value_entity(date), date) } }),
        workload("filter_datetime_range", :filter, { spec: { name: datetime.name, op: :gte, value: value_for(first_value_entity(datetime), datetime) } }),
        workload("filter_integer_array_any", :filter, { spec: { name: integer_array.name, op: :any_eq, value: value_for(first_value_entity(integer_array), integer_array).first } }),
        workload("filter_combined3", :filter, { spec: combined_fields.map { |definition| { name: definition.name, op: :eq, value: combined_values.fetch(definition.name) } } }),
        workload("filter_null", :filter, { spec: { name: integer.name, op: :is_null, value: nil } }),
        workload("filter_null_include_missing", :filter, { spec: { name: integer.name, op: :is_null, value: nil, include_missing: true } }),
        workload("sort", :sort, { limit: 100 }),
        workload("create", :create!, { attrs: values_for(probe_id) }, write: true),
        workload("update_integer", :update!, { id: write_id, attrs: { integer.name => write_integer + 1 } }, write: true),
        workload("update_decimal", :update!, { id: write_id, attrs: { decimal.name => write_decimal + BigDecimal("0.01") } }, write: true),
        workload("update_boolean", :update!, { id: write_id, attrs: { boolean.name => write_boolean } }, write: true),
        workload("update_text", :update!, { id: write_id, attrs: { text.name => "updated-#{@seed}" } }, write: true),
        workload("update_date", :update!, { id: write_id, attrs: { date.name => EPOCH_DATE + 900 } }, write: true),
        workload("update_datetime", :update!, { id: write_id, attrs: { datetime.name => EPOCH_TIME + 900 } }, write: true),
        workload("update_integer_array", :update!, { id: write_id, attrs: { integer_array.name => [1, 2, 3] } }, write: true),
        workload("update_json", :update!, { id: write_id, attrs: { json.name => { "rank" => 7, "active" => true, "label" => "updated" } } }, write: true),
        workload("update_multi", :update!, { id: write_id, attrs: {
          integer.name => write_integer + 2,
          text.name => "multi-#{@seed}",
          boolean.name => write_boolean,
          decimal.name => write_decimal + BigDecimal("0.02"),
          date.name => EPOCH_DATE + 901,
        } }, write: true),
        workload("batch_update", :batch_update!, { ids: (1..[100, @entity_count].min).to_a, attrs: { integer.name => write_integer + 3 } }, write: true),
      ]
    end

    # Converts a value to the canonical representation used by text EAV and
    # JSONB documents.  Decimal values deliberately become JSON numbers (a
    # Float here is safe because fixture decimals have two fractional digits),
    # while dates and times use fixed UTC ISO forms.
    def json_value(field_or_name, value)
      return nil if value.nil?

      field = field_or_name.is_a?(Field) ? field_or_name : field(field_or_name)
      case field.type
      when :decimal then value.to_f
      when :date then value.iso8601
      when :datetime then value.utc.iso8601(6)
      when :integer_array then Array(value).map(&:to_i)
      when :json then deep_json_value(value)
      else value
      end
    end

    def text_value(field_or_name, value)
      return nil if value.nil?

      field = field_or_name.is_a?(Field) ? field_or_name : field(field_or_name)
      case field.type
      when :decimal then BigDecimal(value.to_s).to_s("F")
      when :date then value.iso8601
      when :datetime then value.utc.iso8601(6)
      when :integer_array, :json then JSON.generate(json_value(field, value))
      when :boolean then value ? "true" : "false"
      else value.to_s
      end
    end

    def decode(field_or_name, value)
      return nil if value.nil?

      field = field_or_name.is_a?(Field) ? field_or_name : self.field(field_or_name)
      case field.type
      when :integer then Integer(value)
      when :decimal then BigDecimal(value.to_s)
      when :boolean then ActiveModel::Type::Boolean.new.cast(value)
      when :text then value.to_s
      when :date then value.is_a?(Date) ? value : Date.iso8601(value.to_s)
      when :datetime then value.is_a?(Time) ? value.utc : Time.iso8601(value.to_s).utc
      when :integer_array
        parsed = value.is_a?(String) ? JSON.parse(value) : value
        Array(parsed).map(&:to_i)
      when :json then JSON.parse(value.is_a?(String) ? value : JSON.generate(value))
      else value
      end
    end

    private

    def positive_integer(value, name)
      integer = Integer(value)
      raise ArgumentError, "#{name} must be positive" unless integer.positive?

      integer
    rescue TypeError, ArgumentError
      raise ArgumentError, "#{name} must be a positive integer"
    end

    def percentage(value, name)
      integer = Integer(value)
      raise ArgumentError, "#{name} must be between 0 and 100" unless integer.between?(0, 100)

      integer
    rescue TypeError, ArgumentError
      raise ArgumentError, "#{name} must be an integer between 0 and 100"
    end

    # A small integer mixer gives each cell an independent, reproducible
    # state without depending on Ruby's version-specific Random sequence.
    def mix(entity_id, field_index)
      x = (@seed ^ (entity_id * 0x9E37_79B1) ^ ((field_index + 1) * 0x85EB_CA6B)) & 0xFFFF_FFFF
      x ^= x >> 16
      x = (x * 0x7FEB_352D) & 0xFFFF_FFFF
      x ^= x >> 15
      x = (x * 0x846C_A68B) & 0xFFFF_FFFF
      x ^ (x >> 16)
    end

    def deep_json_value(value)
      case value
      when Hash then value.transform_values { |child| deep_json_value(child) }
      when Array then value.map { |child| deep_json_value(child) }
      when BigDecimal then value.to_f
      when Date then value.iso8601
      when Time then value.utc.iso8601(6)
      else value
      end
    end

    def canonical_cells
      @fields.flat_map do |definition|
        1.upto(@entity_count).filter_map do |id|
          state = state_for(id, definition.index)
          next if state == :missing

          value = state == :null ? nil : json_value(definition, value_for(id, definition))
          [id, definition.name, state, value]
        end
      end
    end

    def first_state_entity(definition, state)
      1.upto(@entity_count).find { |id| state_for(id, definition.index) == state } || 1
    end

    def first_value_entity(definition)
      first_state_entity(definition, :value)
    end

    def first_entity_with_values(definitions)
      1.upto(@entity_count).find do |id|
        definitions.all? { |definition| state_for(id, definition.index) == :value }
      end || first_value_entity(definitions.first)
    end

    def write_values_for(id, definitions)
      definitions.to_h do |definition|
        value = state_for(id, definition.index) == :value ? value_for(id, definition) : value_for(first_value_entity(definition), definition)
        [definition.name, value]
      end
    end

    def workload(name, method, arguments, write: false)
      { name: name, method: method, arguments: arguments, write: write }
    end
  end
end
