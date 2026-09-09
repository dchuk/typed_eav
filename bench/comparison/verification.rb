# frozen_string_literal: true

require "digest"

module Comparison
  # Independent logical expectations, evaluated outside timing. A failed check
  # makes the observation an error rather than publishing a fast wrong answer.
  module Verification
    def verify_loaded_data!
      integer = @fixtures.fields.find { |field| field.type == :integer }
      ids = [1, @fixtures.entity_count / 2, @fixtures.entity_count]
      %i[null missing value].each do |state|
        ids << (1..@fixtures.entity_count).find { |id| @fixtures.state_for(id, integer.index) == state }
      end
      ids = ids.compact.uniq
      checks = {}
      @adapters.each do |name, adapter|
        ids.each do |id|
          verify_equal!(adapter.read_one(id), verify_fixture_row(id), "#{name} fixture #{id}")
        end
        id = ids.first
        before = adapter.read_one(id)
        rejected = false
        begin
          adapter.update!(id, { integer.name => "not-an-integer" })
        rescue ArgumentError, ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid
          rejected = true
        end
        raise "#{name} accepted an invalid integer" unless rejected

        verify_equal!(adapter.read_one(id), before, "#{name} rejected write changed data")
        checks[name] = { "probe_ids" => ids, "fixture_reads" => "passed", "invalid_integer" => "rejected_without_change" }
      end
      @result["validation"] = {
        "scope" => "sampled fixture reads; every measured operation checked against logical expectations",
        "checks" => checks,
        "fixtures" => @fixtures.metadata.merge("actual_population" => @fixtures.validation),
      }
    end

    def verify_observation!(adapter, method, arguments, value)
      case method.to_sym
      when :read_one
        verify_equal!(value, verify_fixture_row(arguments.fetch(:id), arguments[:fields]), "read_one")
      when :read_page
        expected = arguments.fetch(:ids).map { |id| verify_fixture_row(id, arguments[:fields]) }
        verify_equal!(value, expected, "read_page")
      when :filter
        expected = verify_cached([:filter, arguments.fetch(:spec)]) do
          @fixtures.each_entity.filter_map do |entity|
            entity.id if verify_filter_match?(entity.values, arguments.fetch(:spec))
          end
        end
        verify_equal!(value, expected, "filter")
      when :sort
        expected = verify_cached([:sort, arguments.fetch(:limit, 100)]) do
          field = @fixtures.fields.find { |item| item.type == :integer }
          (1..@fixtures.entity_count).sort_by do |id|
            item = @fixtures.values_for(id)[field.name]
            [item.nil? ? 1 : 0, item || 0, id]
          end.first(arguments.fetch(:limit, 100))
        end
        verify_equal!(value, expected, "sort")
      when :create!
        expected = { "id" => Integer(value) }.merge(arguments.fetch(:attrs).transform_keys(&:to_s).reject { |key, _| key == "id" })
        verify_equal!(adapter.read_one(Integer(value)), expected, "created entity")
      when :update!, :batch_update!
        ids = method.to_sym == :update! ? [arguments.fetch(:id)] : arguments.fetch(:ids)
        expected_return = method.to_sym == :update! ? ids.first : ids.length
        verify_equal!(value, expected_return, "write return value")
        attrs = arguments.fetch(:attrs).transform_keys(&:to_s)
        expected = ids.map { |id| verify_fixture_row(id).merge(attrs) }
        verify_equal!(adapter.read_page(ids), expected, "persisted write")
      else
        raise ArgumentError, "no correctness check for #{method}"
      end
      true
    end

    private

    def verify_fixture_row(id, fields = nil)
      values = @fixtures.values_for(id)
      values = values.slice(*Array(fields).map(&:to_s)) if fields
      { "id" => id.to_i }.merge(values)
    end

    def verify_cached(key)
      @verification_cache ||= {}
      @verification_cache.fetch(key) { @verification_cache[key] = yield }
    end

    def verify_filter_match?(values, spec, include_missing: false)
      return spec.all? { |item| verify_filter_match?(values, item, include_missing: include_missing) } if spec.is_a?(Array)

      spec = spec.transform_keys(&:to_s)
      include_missing = spec.fetch("include_missing", include_missing)
      return verify_filter_match?(values, spec.fetch("filters"), include_missing: include_missing) if spec.key?("filters")

      name = spec["name"] || spec.fetch("field")
      name = name.to_s
      op = (spec["op"] || spec.fetch("operator", :eq)).to_sym
      wanted = spec["value"]
      present = values.key?(name)
      actual = values[name]
      case op
      when :is_null then actual.nil? && (present || include_missing)
      when :is_not_null then present && !actual.nil?
      when :eq then (present || (include_missing && wanted.nil?)) && actual == wanted
      when :any_eq, :array_contains then present && !actual.nil? && actual.include?(wanted)
      when :gte, :gteq then present && !actual.nil? && actual >= wanted
      when :gt then present && !actual.nil? && actual > wanted
      when :lte, :lteq then present && !actual.nil? && actual <= wanted
      when :lt then present && !actual.nil? && actual < wanted
      when :between
        return false unless present && !actual.nil?
        wanted.is_a?(Range) ? wanted.cover?(actual) : actual >= wanted[0] && actual <= wanted[1]
      else raise ArgumentError, "no oracle for filter #{op}"
      end
    end

    def verify_equal!(actual, expected, label)
      return if verify_canonical(actual) == verify_canonical(expected)

      raise "#{label} correctness mismatch (expected #{verify_digest(expected)}, got #{verify_digest(actual)})"
    end

    def verify_digest(value)
      Digest::SHA256.hexdigest(JSON.generate(verify_canonical(value)))
    end

    def verify_canonical(value)
      case value
      when Hash then value.transform_keys(&:to_s).sort.to_h.transform_values { |item| verify_canonical(item) }
      when Array then value.map { |item| verify_canonical(item) }
      when BigDecimal then { "decimal" => value.to_s("F") }
      when Time, ActiveSupport::TimeWithZone then { "time" => value.utc.iso8601(6) }
      when Date then { "date" => value.iso8601 }
      else value
      end
    end
  end
end
