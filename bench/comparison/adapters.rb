# frozen_string_literal: true

# Storage adapters used by the small PostgreSQL comparison harness.  The
# adapters deliberately share the same logical fixture contract and return
# ordinary Ruby values.  The benchmark runner is responsible for timing calls;
# setup and fixture loading are intentionally outside the timed sections.
require "active_record"
require "json"
require "json_schemer"
require "time"

module Comparison
  module Adapters
    class Base
      TYPE_COLUMNS = {
        integer: :integer_value,
        decimal: :decimal_value,
        boolean: :boolean_value,
        text: :string_value,
        date: :date_value,
        datetime: :datetime_value,
        integer_array: :json_value,
        json: :json_value,
      }.freeze

      attr_reader :connection, :fixtures

      def initialize(connection = nil, fixtures = nil, **options)
        @connection = options.delete(:connection) || connection || ActiveRecord::Base.connection
        @fixtures = options.delete(:fixtures) || fixtures
        @prefix = options.delete(:prefix) || self.class::PREFIX
        raise ArgumentError, "unknown adapter options: #{options.keys.join(", ")}" unless options.empty?
      end

      def setup!
        raise NotImplementedError, "#{self.class} must implement setup!"
      end

      def load!(new_fixtures = fixtures)
        @fixtures = new_fixtures || raise(ArgumentError, "fixtures are required")
        raise NotImplementedError, "#{self.class} must implement load!"
      end

      def reset!(new_fixtures = fixtures)
        load!(new_fixtures)
      end

      # Restore only the fixture entities touched by a write workload.  The
      # runner uses this between write workloads so a reset does not have to
      # reload the complete fixture set.
      def reset_records!(_ids)
        raise NotImplementedError, "#{self.class} must implement reset_records!"
      end

      def read_one(_id, fields: nil)
        raise NotImplementedError
      end

      def read_page(_ids, fields: nil)
        raise NotImplementedError
      end

      def filter(_spec)
        raise NotImplementedError
      end

      def sort(limit: 100)
        raise NotImplementedError
      end

      def create!(_attrs)
        raise NotImplementedError
      end

      def update!(_id, _attrs)
        raise NotImplementedError
      end

      def batch_update!(_ids, _attrs)
        raise NotImplementedError
      end

      def storage
        {
          "adapter" => adapter_name,
          "tables" => storage_tables.to_h { |name| [name, relation_size(name)] },
        }
      end

      def diagnostic_queries
        {}
      end

      def adapter_name
        self.class.name.split("::").last
      end

      protected

      def table(name)
        "#{@prefix}_#{name}"
      end

      def storage_tables
        []
      end

      def quote(value)
        connection.quote(value)
      end

      def quote_identifier(value)
        connection.quote_column_name(value.to_s)
      end

      def execute(sql)
        connection.execute(sql)
      end

      def select_all(sql)
        connection.select_all(sql).to_a
      end

      def select_value(sql)
        connection.select_value(sql)
      end

      def transaction(&)
        connection.transaction(&)
      end

      def now
        Time.now.utc
      end

      def require_fixtures!
        raise ArgumentError, "fixtures are required" unless fixtures
      end

      def reset_fixture_ids(ids)
        require_fixtures!

        Array(ids).map { |id| Integer(id) }.uniq.select do |id|
          id.between?(1, fixtures.entity_count)
        end
      end

      def install_fixtures!(new_fixtures)
        @fixtures = new_fixtures || raise(ArgumentError, "fixtures are required")
        @fields_by_name = fixtures.fields.to_h { |field| [field.name, field] }
      end

      def field(name)
        @fields_by_name.fetch(name.to_s) do
          raise ArgumentError, "unknown benchmark field #{name.inspect}"
        end
      end

      def normalize_attrs(attrs, allow_id: true)
        hash = attrs.to_h.transform_keys(&:to_s)
        id = hash.delete("id") if allow_id
        validate_attr_names!(hash)
        [id, hash]
      end

      def validate_attr_names!(attrs)
        unknown = attrs.keys - @fields_by_name.keys
        return if unknown.empty?

        raise ArgumentError, "unknown benchmark fields: #{unknown.join(", ")}"
      end

      def projection_fields(fields)
        return fixtures.fields unless fields

        Array(fields).map { |name| field(name) }.uniq
      end

      def output(id, values, fields: nil)
        selected = projection_fields(fields)
        selected.each_with_object({ "id" => id.to_i }) do |field_definition, result|
          next unless values.key?(field_definition.name)

          result[field_definition.name] = fixtures.decode(field_definition, values[field_definition.name])
        end
      end

      def canonical_value(field_definition, value)
        return nil if value.nil?

        fixtures.decode(field_definition, value)
      end

      def insert_many(table_name, columns, rows, batch_size: 1_000)
        rows.each_slice(batch_size) do |batch|
          next if batch.empty?

          values_sql = batch.map do |row|
            "(#{row.map { |value| quote(value) }.join(", ")})"
          end.join(", ")
          execute("INSERT INTO #{quote_identifier(table_name)} (#{columns.map { |c| quote_identifier(c) }.join(", ")}) VALUES #{values_sql}")
        end
      end

      def relation_size(name)
        row = connection.select_one(<<~SQL)
          SELECT pg_relation_size(#{quote(name)}::regclass)::bigint AS heap_bytes,
                 pg_indexes_size(#{quote(name)}::regclass)::bigint AS index_bytes,
                 pg_total_relation_size(#{quote(name)}::regclass)::bigint AS total_bytes,
                 (SELECT reltuples::bigint FROM pg_class WHERE oid=#{quote(name)}::regclass) AS estimated_rows
        SQL
        row.transform_values { |value| value.nil? ? nil : value.to_i }
      end

      def next_entity_id(entity_table)
        select_value("SELECT COALESCE(MAX(id), 0) + 1 FROM #{quote_identifier(entity_table)}").to_i
      end

      def normalize_filter_input(spec)
        include_missing = false
        if spec.is_a?(Hash)
          include_missing = spec[:include_missing] || spec["include_missing"] || false
          spec = spec[:filters] || spec["filters"] || spec
        end

        filters = if spec.is_a?(Hash) && filter_hash?(spec)
                     [spec]
                   elsif spec.is_a?(Hash)
                     spec.values
                   else
                     Array(spec)
                   end
        filters = filters.map do |raw|
          hash = raw.to_h.transform_keys(&:to_s)
          name = hash["field"] || hash["name"] || hash["n"]
          operator = hash["op"] || hash["operator"] || :eq
          value = hash.key?("value") ? hash["value"] : hash["v"]
          raise ArgumentError, "filter is missing a field name" unless name

          { field: field(name), operator: operator.to_sym, value: value }
        end
        [filters, include_missing]
      end

      def filter_hash?(hash)
        (hash.keys.map(&:to_s) & %w[field name n op operator value v]).any?
      end

      def normalized_operator(operator)
        { array_contains: :any_eq, contains_any: :any_eq }.fetch(operator.to_sym, operator.to_sym)
      end

      def sql_literal_for(field_definition, value)
        fixtures.text_value(field_definition, canonical_value(field_definition, value))
      end

      def canonical_json(value)
        JSON.generate(value, max_nesting: false)
      end
    end

    # TypedEAV uses the gem's public model/query/write surface for measured
    # reads and writes.  Fixture loading is direct SQL so field validation and
    # millions of individual callbacks do not dominate setup.
    class TypedEAV < Base
      PREFIX = "typed_eav"
      FIELD_TABLE = "typed_eav_fields"
      VALUE_TABLE = "typed_eav_values"
      FIELD_CLASSES = {
        integer: ::TypedEAV::Field::Integer,
        decimal: ::TypedEAV::Field::Decimal,
        boolean: ::TypedEAV::Field::Boolean,
        text: ::TypedEAV::Field::Text,
        date: ::TypedEAV::Field::Date,
        datetime: ::TypedEAV::Field::DateTime,
        integer_array: ::TypedEAV::Field::IntegerArray,
        json: ::TypedEAV::Field::Json,
      }.freeze

      def initialize(*args, **options)
        super
      end

      def setup!
        require_typed_tables!
        @setup = true
        self
      end

      def load!(new_fixtures = fixtures)
        require_fixtures!
        install_fixtures!(new_fixtures)
        setup! unless @setup
        truncate_data
        create_fields
        load_values
        analyze_tables
        self
      end

      def reset_records!(ids)
        selected_ids = reset_fixture_ids(ids)
        entity_type = host_class.polymorphic_name

        transaction do
          execute(<<~SQL)
            DELETE FROM #{quote_identifier(VALUE_TABLE)}
            WHERE entity_type = #{quote(entity_type)}
              AND entity_id > #{fixtures.entity_count}
          SQL
          host_class.unscoped.where("id > ?", fixtures.entity_count).delete_all

          unless selected_ids.empty?
            id_list = selected_ids.join(", ")
            execute(<<~SQL)
              DELETE FROM #{quote_identifier(VALUE_TABLE)}
              WHERE entity_type = #{quote(entity_type)}
                AND entity_id IN (#{id_list})
            SQL
            load_values(selected_ids.map { |id| fixtures.entity(id) })
          end
        end
        self
      end

      def read_one(id = nil, fields: nil, **kwargs)
        id ||= kwargs.fetch(:id)
        entity = host_class.unscoped.find(id)
        row = host_class.typed_eav_hash_for([entity], fields: fields).fetch(entity.id, {})
        output(entity.id, row, fields: fields)
      end

      def read_page(ids = nil, fields: nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        ids = Array(ids).map(&:to_i)
        return [] if ids.empty?

        entities = host_class.unscoped.where(id: ids).to_a.index_by(&:id)
        hashes = host_class.typed_eav_hash_for(entities.values, fields: fields)
        ids.filter_map do |id|
          next unless entities.key?(id)

          output(id, hashes.fetch(id, {}), fields: fields)
        end
      end

      def filter(spec = nil, **kwargs)
        spec ||= kwargs.fetch(:spec)
        filters, include_missing = normalize_filter_input(spec)
        return host_class.unscoped.order(:id).pluck(:id) if filters.empty?

        relation = host_class.unscoped.where_typed_eav(
          *filters.map { |item| { name: item[:field].name, op: normalized_operator(item[:operator]), value: item[:value] } },
          include_missing: include_missing,
        )
        relation.order(:id).pluck(:id).map(&:to_i)
      end

      def sort(limit: 100)
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        host_class.unscoped.order_typed_eav(definition.name).order(:id).limit(Integer(limit)).pluck(:id).map(&:to_i)
      end

      def create!(attrs = nil, **kwargs)
        attrs ||= kwargs.fetch(:attrs)
        id, values = normalize_attrs(attrs)
        id ||= next_entity_id(host_class.table_name)
        entity = host_class.new(id: id)
        values.each { |name, value| entity.set_typed_eav_value(name, value) }
        entity.save!
        id
      end

      def update!(id = nil, attrs = nil, **kwargs)
        id ||= kwargs.fetch(:id)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        entity = host_class.unscoped.find(id)
        values.each { |name, value| entity.set_typed_eav_value(name, value) }
        entity.save!
        id.to_i
      end

      def batch_update!(ids = nil, attrs = nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        entities = host_class.unscoped.where(id: Array(ids)).to_a
        result = host_class.bulk_set_typed_eav_values(entities, values, version_grouping: :none)
        unless result.fetch(:errors_by_record).empty?
          raise "TypedEAV bulk update failed: #{result.fetch(:errors_by_record).inspect}"
        end
        entities.length
      end

      def storage
        super.merge("entity_type" => host_class.polymorphic_name)
      end

      def diagnostic_queries
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        {
          "read_one" => host_class.unscoped.where(id: 1).to_sql,
          "filter" => host_class.unscoped.where_typed_eav(
            { name: definition.name, op: :eq, value: fixtures.value_for(1, definition) },
          ).to_sql,
          "sort" => host_class.unscoped.order_typed_eav(definition.name).order(:id).limit(100).to_sql,
        }
      end

      private

      def normalized_operator(operator)
        normalized = super
        { gte: :gteq, lte: :lteq }.fetch(normalized, normalized)
      end

      def host_class
        return ::Comparison::Entity if defined?(::Comparison::Entity)

        raise "Comparison::Entity must be booted before using the TypedEAV adapter"
      end

      def require_typed_tables!
        return if connection.data_source_exists?(FIELD_TABLE) && connection.data_source_exists?(VALUE_TABLE)

        raise "TypedEAV migrations are not installed (expected #{FIELD_TABLE} and #{VALUE_TABLE})"
      end

      def truncate_data
        host_class.unscoped.where("id > ?", fixtures.entity_count).delete_all
        execute("TRUNCATE #{quote_identifier(VALUE_TABLE)}, #{quote_identifier(FIELD_TABLE)} RESTART IDENTITY CASCADE")
        ::TypedEAV::Field::Base.reset_column_information
        ::TypedEAV::Value.reset_column_information
      end

      def create_fields
        timestamp = now
        fixtures.fields.each_with_index do |definition, index|
          FIELD_CLASSES.fetch(definition.type).create!(
            name: definition.name,
            entity_type: host_class.polymorphic_name,
            required: false,
            sort_order: index,
            options: {},
            default_value_meta: {},
            field_dependent: "destroy",
            created_at: timestamp,
            updated_at: timestamp,
          )
        end
        @field_records = ::TypedEAV::Field::Base.where(entity_type: host_class.polymorphic_name).index_by(&:name)
      end

      def load_values(entities = fixtures.each_entity)
        columns = %i[entity_type entity_id field_id string_value text_value boolean_value integer_value decimal_value date_value datetime_value json_value created_at updated_at]
        timestamp = now
        rows = []
        entities.each do |entity|
          entity.values.each do |name, value|
            definition = field(name)
            cells = Array.new(8)
            case definition.type
            when :text then cells[0] = value
            when :boolean then cells[2] = value
            when :integer then cells[3] = value
            when :decimal then cells[4] = value
            when :date then cells[5] = value
            when :datetime then cells[6] = value
            when :integer_array, :json
              cells[7] = canonical_json(fixtures.json_value(definition, value))
            end
            rows << [host_class.polymorphic_name, entity.id, @field_records.fetch(name).id, *cells, timestamp, timestamp]
            if rows.length >= 1_000
              insert_many(VALUE_TABLE, columns, rows)
              rows.clear
            end
          end
        end
        insert_many(VALUE_TABLE, columns, rows) unless rows.empty?
      end

      def analyze_tables
        [FIELD_TABLE, VALUE_TABLE, host_class.table_name].each { |name| execute("ANALYZE #{quote_identifier(name)}") }
      end

      def storage_tables
        [host_class.table_name, FIELD_TABLE, VALUE_TABLE]
      end
    end

    # App-managed JSONB document.  JSONB itself is identical in both modes;
    # JSONBIndexed adds expression indexes for the scalar fields used by the
    # benchmark's equality/range/sort probes.
    class JSONB < Base
      PREFIX = "comparison_jsonb"

      class Document < ::ActiveRecord::Base
        self.table_name = "comparison_jsonb_entities"
        class_attribute :comparison_validator, instance_accessor: false

        validate :validate_comparison_payload

        private

        def validate_comparison_payload
          validator = self.class.comparison_validator
          return unless validator

          error = validator.call(payload)
          errors.add(:payload, error) if error
        end
      end

      class IndexedDocument < Document
        self.table_name = "comparison_jsonb_indexed_entities"
      end

      def initialize(*args, **options)
        @indexed = options.delete(:indexed) || false
        super(*args, **options.merge(prefix: @indexed ? "#{PREFIX}_indexed" : PREFIX))
        @schema = nil
        @schemer = nil
      end

      def indexed?
        @indexed
      end

      def setup!
        execute("DROP TABLE IF EXISTS #{quote_identifier(entity_table)} CASCADE")
        execute(<<~SQL)
          CREATE TABLE #{quote_identifier(entity_table)} (
            id bigint PRIMARY KEY,
            payload jsonb NOT NULL,
            created_at timestamp(6) NOT NULL,
            updated_at timestamp(6) NOT NULL
          )
        SQL
        execute("CREATE INDEX #{index_name("document")} ON #{quote_identifier(entity_table)} USING gin (payload)")
        create_expression_indexes if indexed?
        @schema = schema_for(fixtures)
        @schemer = JSONSchemer.schema(@schema)
        configure_document_model!
        @setup = true
        self
      end

      def load!(new_fixtures = fixtures)
        require_fixtures!
        install_fixtures!(new_fixtures)
        setup! unless @setup
        @schema = schema_for(fixtures)
        @schemer = JSONSchemer.schema(@schema)
        configure_document_model!
        execute("TRUNCATE #{quote_identifier(entity_table)} RESTART IDENTITY")
        timestamp = now
        rows = fixtures.each_entity.map do |entity|
          [entity.id, canonical_json(entity.values.to_h { |name, value| [name, fixtures.json_value(field(name), value)] }), timestamp, timestamp]
        end
        insert_many(entity_table, %i[id payload created_at updated_at], rows)
        execute("ANALYZE #{quote_identifier(entity_table)}")
        self
      end

      def reset_records!(ids)
        selected_ids = reset_fixture_ids(ids)

        transaction do
          document_class.unscoped.where("id > ?", fixtures.entity_count).delete_all
          unless selected_ids.empty?
            document_class.unscoped.where(id: selected_ids).delete_all
            timestamp = now
            rows = selected_ids.map do |id|
              entity = fixtures.entity(id)
              [entity.id, canonical_json(entity.values.to_h { |name, value| [name, fixtures.json_value(field(name), value)] }), timestamp, timestamp]
            end
            insert_many(entity_table, %i[id payload created_at updated_at], rows)
          end
        end
        self
      end

      def read_one(id = nil, fields: nil, **kwargs)
        id ||= kwargs.fetch(:id)
        payload = document_class.unscoped.find(id).payload
        output(id, project_payload(payload, fields), fields: fields)
      end

      def read_page(ids = nil, fields: nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        ids = Array(ids).map(&:to_i)
        return [] if ids.empty?

        records = document_class.unscoped.where(id: ids).to_a.index_by(&:id)
        ids.filter_map do |id|
          next unless records.key?(id)

          output(id, project_payload(records.fetch(id).payload, fields), fields: fields)
        end
      end

      def filter(spec = nil, **kwargs)
        spec ||= kwargs.fetch(:spec)
        filters, include_missing = normalize_filter_input(spec)
        return select_value_ids("TRUE") if filters.empty?

        predicates = filters.map { |item| json_predicate(item[:field], normalized_operator(item[:operator]), item[:value], include_missing: include_missing) }
        select_value_ids(predicates.join(" AND "))
      end

      def sort(limit: 100)
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        expression = json_sort_expression(definition)
        select_value_ids("TRUE", order: "#{expression} ASC NULLS LAST, id ASC", limit: limit)
      end

      def create!(attrs = nil, **kwargs)
        attrs ||= kwargs.fetch(:attrs)
        id, values = normalize_attrs(attrs)
        id ||= next_entity_id(entity_table)
        payload = values_to_document(values)
        timestamp = now
        document_class.create!(id: id, payload: payload, created_at: timestamp, updated_at: timestamp)
        id
      end

      def update!(id = nil, attrs = nil, **kwargs)
        id ||= kwargs.fetch(:id)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        update_document!(id, values)
        id.to_i
      end

      def batch_update!(ids = nil, attrs = nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        transaction { Array(ids).each { |id| update_document!(id, values) } }
        Array(ids).length
      end

      def storage
        super.merge("indexing" => indexed? ? "gin_plus_expression" : "gin")
      end

      def diagnostic_queries
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        {
          "read_one" => "SELECT payload FROM #{quote_identifier(entity_table)} WHERE id = 1",
          "filter" => "SELECT id FROM #{quote_identifier(entity_table)} WHERE #{json_predicate(definition, :eq, fixtures.value_for(1, definition))}",
          "sort" => "SELECT id FROM #{quote_identifier(entity_table)} ORDER BY #{json_sort_expression(definition)} ASC NULLS LAST, id ASC LIMIT 100",
        }
      end

      protected

      def entity_table
        table("entities")
      end

      def storage_tables
        [entity_table]
      end

      private

      def index_name(kind)
        "#{@prefix}_#{kind}"
      end

      def create_expression_indexes
        queried_types = %i[integer decimal boolean text date datetime]
        definitions = queried_types.filter_map { |type| fixtures.fields.find { |item| item.type == type } }
        definitions.each do |definition|
          key = quote(definition.name)
          text_expression = "payload ->> #{key}"
          expression, operator = case definition.type
                                 when :integer then ["((#{text_expression})::bigint)", ""]
                                 when :decimal then ["((#{text_expression})::numeric)", ""]
                                 when :boolean then ["((#{text_expression})::boolean)", ""]
                                 when :date, :datetime then ["(#{text_expression})", ""]
                                 when :text then ["(#{text_expression})", " text_pattern_ops"]
                                 end
          suffix = definition.name.delete("_")
          if operator.include?("gin")
            execute("CREATE INDEX #{index_name(suffix)} ON #{quote_identifier(entity_table)} USING gin (#{expression} jsonb_path_ops) WHERE payload -> #{key} IS NOT NULL")
          else
            execute("CREATE INDEX #{index_name(suffix)} ON #{quote_identifier(entity_table)} (#{expression}#{operator}) WHERE payload ->> #{key} IS NOT NULL")
          end
        end
      end

      def schema_for(current_fixtures)
        properties = current_fixtures.fields.to_h do |definition|
          type = case definition.type
                 when :integer then "integer"
                 when :decimal then "number"
                 when :boolean then "boolean"
                 when :integer_array then { "type" => ["array", "null"], "items" => { "type" => "integer" } }
                 when :json then { "type" => ["object", "null"] }
                 when :date then { "type" => ["string", "null"], "format" => "date" }
                 when :datetime then { "type" => ["string", "null"], "format" => "date-time" }
                 else "string"
                 end
          [definition.name, type.is_a?(Hash) ? type : { "type" => [type, "null"] }]
        end
        {
          "$schema" => "https://json-schema.org/draft/2020-12/schema",
          "type" => "object",
          "properties" => properties,
          "additionalProperties" => false,
        }
      end

      def values_to_document(values)
        values.to_h { |name, value| [name, fixtures.json_value(field(name), value)] }
      end

      def fetch_payload(id)
        document_class.unscoped.find(id).payload
      end

      def project_payload(payload, fields)
        projection_fields(fields).each_with_object({}) do |definition, values|
          values[definition.name] = payload[definition.name] if payload.key?(definition.name)
        end
      end

      def update_document!(id, values)
        record = document_class.unscoped.find(id)
        record.payload = record.payload.merge(values_to_document(values))
        record.updated_at = now
        record.save!
      end

      def validate_document!(payload)
        error = @schemer.validate(payload).first
        raise ArgumentError, "JSON Schema validation failed: #{error.inspect}" if error

        true
      end

      def json_predicate(definition, operator, raw_value, include_missing: false)
        key = quote(definition.name)
        exists = "payload ? #{key}"
        text_expression = "payload ->> #{key}"
        normalized = canonical_value(definition, raw_value)
        operator = operator.to_sym
        case operator
        when :eq
          if normalized.nil?
            "#{exists} AND jsonb_typeof(payload -> #{key}) = 'null'"
          elsif definition.type == :json || definition.type == :integer_array
            "payload -> #{key} = #{quote(canonical_json(fixtures.json_value(definition, normalized)))}::jsonb"
          elsif indexed?
            "#{exists} AND #{json_scalar_expression(definition)} = #{quote(sql_literal_for(definition, normalized))}"
          else
            "payload @> #{quote(canonical_json({ definition.name => fixtures.json_value(definition, normalized) }))}::jsonb"
          end
        when :gt, :gte, :lt, :lte, :between
          operator_sql = { gt: ">", gte: ">=", lt: "<", lte: "<=", between: nil }.fetch(operator)
          if operator == :between
            bounds = raw_value.is_a?(Range) ? [raw_value.begin, raw_value.end] : Array(raw_value)
            raise ArgumentError, ":between expects two bounds" unless bounds.length == 2

            left = json_predicate(definition, :gte, bounds[0])
            right = json_predicate(definition, raw_value.is_a?(Range) && raw_value.exclude_end? ? :lt : :lte, bounds[1])
            return "(#{left}) AND (#{right})"
          end
          comparison = if %i[integer decimal].include?(definition.type)
                         "(#{text_expression})::#{definition.type == :integer ? "bigint" : "numeric"} #{operator_sql} #{quote(sql_literal_for(definition, normalized))}"
                       else
                         "#{text_expression} #{operator_sql} #{quote(sql_literal_for(definition, normalized))}"
                       end
          "#{exists} AND #{comparison}"
        when :contains, :starts_with, :ends_with
          pattern = case operator
                    when :contains then "%#{normalized}%"
                    when :starts_with then "#{normalized}%"
                    else "%#{normalized}"
                    end
          "#{exists} AND #{text_expression} ILIKE #{quote(pattern)}"
        when :any_eq
          element = Integer(raw_value)
          "#{exists} AND payload -> #{key} @> #{quote(canonical_json([element]))}::jsonb"
        when :is_null
          if include_missing
            "(NOT (#{exists}) OR jsonb_typeof(payload -> #{key}) = 'null')"
          else
            "#{exists} AND jsonb_typeof(payload -> #{key}) = 'null'"
          end
        when :is_not_null
          "#{exists} AND jsonb_typeof(payload -> #{key}) <> 'null'"
        else
          raise ArgumentError, "unsupported JSONB filter operator #{operator.inspect}"
        end
      end

      def json_sort_expression(definition)
        return json_scalar_expression(definition) if indexed?

        key = quote(definition.name)
        expression = "payload ->> #{key}"
        case definition.type
        when :integer then "(#{expression})::bigint"
        when :decimal then "(#{expression})::numeric"
        else expression
        end
      end

      def select_value_ids(predicate, order: "id ASC", limit: nil)
        sql = "SELECT id FROM #{quote_identifier(entity_table)} WHERE #{predicate} ORDER BY #{order}"
        sql += " LIMIT #{Integer(limit)}" if limit
        select_all(sql).map { |row| row.fetch("id").to_i }
      end

      def json_scalar_expression(definition)
        key = quote(definition.name)
        expression = "payload ->> #{key}"
        case definition.type
        when :integer then "(#{expression})::bigint"
        when :decimal then "(#{expression})::numeric"
        when :boolean then "(#{expression})::boolean"
        else expression
        end
      end

      def configure_document_model!
        klass = document_class
        klass.table_name = entity_table
        klass.comparison_validator = lambda do |payload|
          error = @schemer.validate(payload).first
          error && "JSON Schema validation failed: #{error.inspect}"
        end
        klass.reset_column_information
      end

      def document_class
        indexed? ? IndexedDocument : Document
      end
    end

    class JSONBIndexed < JSONB
      def initialize(*args, **options)
        options[:indexed] = true
        super
      end
    end

    # A deliberately conventional EAV layout: one text column stores every
    # type and the application casts it for predicates.  This is intentionally
    # simple so its tradeoffs are visible and repeatable.
    class TextEAV < Base
      PREFIX = "comparison_text_eav"
      ENTITY_TABLE = "#{PREFIX}_entities"
      FIELD_TABLE = "#{PREFIX}_fields"
      VALUE_TABLE = "#{PREFIX}_values"

      def setup!
        drop_tables
        execute("CREATE TABLE #{quote_identifier(ENTITY_TABLE)} (id bigint PRIMARY KEY, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL)")
        execute("CREATE TABLE #{quote_identifier(FIELD_TABLE)} (name varchar PRIMARY KEY, type varchar NOT NULL)")
        execute(<<~SQL)
          CREATE TABLE #{quote_identifier(VALUE_TABLE)} (
            entity_id bigint NOT NULL REFERENCES #{quote_identifier(ENTITY_TABLE)}(id) ON DELETE CASCADE,
            field_name varchar NOT NULL REFERENCES #{quote_identifier(FIELD_TABLE)}(name) ON DELETE CASCADE,
            value_present boolean NOT NULL,
            value_text text,
            PRIMARY KEY (entity_id, field_name)
          )
        SQL
        execute("CREATE INDEX comparison_text_eav_lookup ON #{quote_identifier(VALUE_TABLE)} (field_name, value_text) WHERE value_text IS NOT NULL")
        @setup = true
        self
      end

      def load!(new_fixtures = fixtures)
        require_fixtures!
        install_fixtures!(new_fixtures)
        setup! unless @setup
        execute("TRUNCATE #{quote_identifier(VALUE_TABLE)}, #{quote_identifier(FIELD_TABLE)}, #{quote_identifier(ENTITY_TABLE)} RESTART IDENTITY CASCADE")
        insert_many(FIELD_TABLE, %i[name type], fixtures.fields.map { |definition| [definition.name, definition.type.to_s] })
        timestamp = now
        insert_many(ENTITY_TABLE, %i[id created_at updated_at], fixtures.each_entity.map { |entity| [entity.id, timestamp, timestamp] })
        rows = []
        fixtures.each_entity do |entity|
          entity.values.each do |name, value|
            rows << [entity.id, name, true, fixtures.text_value(field(name), value)]
            if rows.length >= 1_000
              insert_many(VALUE_TABLE, %i[entity_id field_name value_present value_text], rows)
              rows.clear
            end
          end
        end
        insert_many(VALUE_TABLE, %i[entity_id field_name value_present value_text], rows) unless rows.empty?
        [ENTITY_TABLE, FIELD_TABLE, VALUE_TABLE].each { |name| execute("ANALYZE #{quote_identifier(name)}") }
        self
      end

      def reset_records!(ids)
        selected_ids = reset_fixture_ids(ids)

        transaction do
          execute("DELETE FROM #{quote_identifier(ENTITY_TABLE)} WHERE id > #{fixtures.entity_count}")
          unless selected_ids.empty?
            id_list = selected_ids.join(", ")
            execute("DELETE FROM #{quote_identifier(ENTITY_TABLE)} WHERE id IN (#{id_list})")

            timestamp = now
            insert_many(
              ENTITY_TABLE,
              %i[id created_at updated_at],
              selected_ids.map { |id| [id, timestamp, timestamp] },
            )

            rows = []
            selected_ids.each do |id|
              fixtures.entity(id).values.each do |name, value|
                rows << [id, name, true, fixtures.text_value(field(name), value)]
                if rows.length >= 1_000
                  insert_many(VALUE_TABLE, %i[entity_id field_name value_present value_text], rows)
                  rows.clear
                end
              end
            end
            insert_many(VALUE_TABLE, %i[entity_id field_name value_present value_text], rows) unless rows.empty?
          end
        end
        self
      end

      def read_one(id = nil, fields: nil, **kwargs)
        id ||= kwargs.fetch(:id)
        rows = value_rows_for([id], fields)
        values = rows.each_with_object({}) { |row, result| result[row.fetch("field_name")] = row["value_text"] }
        output(id, values, fields: fields)
      end

      def read_page(ids = nil, fields: nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        ids = Array(ids).map(&:to_i)
        return [] if ids.empty?

        rows = value_rows_for(ids, fields).group_by { |row| row.fetch("entity_id").to_i }
        ids.map do |id|
          values = rows.fetch(id, []).to_h { |row| [row.fetch("field_name"), row["value_text"]] }
          output(id, values, fields: fields)
        end
      end

      def filter(spec = nil, **kwargs)
        spec ||= kwargs.fetch(:spec)
        filters, include_missing = normalize_filter_input(spec)
        return select_value_ids("TRUE") if filters.empty?

        predicates = filters.map { |item| text_predicate(item[:field], normalized_operator(item[:operator]), item[:value], include_missing: include_missing) }
        select_value_ids(predicates.join(" AND "))
      end

      def sort(limit: 100)
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        expression = text_sort_expression(definition)
        select_value_ids("TRUE", order: "#{expression} ASC NULLS LAST, e.id ASC", limit: limit)
      end

      def create!(attrs = nil, **kwargs)
        attrs ||= kwargs.fetch(:attrs)
        id, values = normalize_attrs(attrs)
        id ||= next_entity_id(ENTITY_TABLE)
        timestamp = now
        transaction do
          insert_many(ENTITY_TABLE, %i[id created_at updated_at], [[id, timestamp, timestamp]])
          write_values(id, values)
        end
        id
      end

      def update!(id = nil, attrs = nil, **kwargs)
        id ||= kwargs.fetch(:id)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        transaction { write_values(id, values) }
        id.to_i
      end

      def batch_update!(ids = nil, attrs = nil, **kwargs)
        ids ||= kwargs.fetch(:ids)
        attrs ||= kwargs.fetch(:attrs)
        _ignored_id, values = normalize_attrs(attrs, allow_id: false)
        ids = Array(ids)
        transaction { ids.each { |id| write_values(id, values) } }
        ids.length
      end

      def diagnostic_queries
        definition = fixtures.fields.find { |item| item.type == :integer } || fixtures.fields.first
        {
          "read_one" => "SELECT field_name, value_text FROM #{quote_identifier(VALUE_TABLE)} WHERE entity_id = 1",
          "filter" => "#{select_ids_sql(text_predicate(definition, :eq, fixtures.value_for(1, definition)))}",
          "sort" => "#{select_ids_sql("TRUE", order: "#{text_sort_expression(definition)} ASC NULLS LAST, e.id ASC", limit: 100)}",
        }
      end

      protected

      def storage_tables
        [ENTITY_TABLE, FIELD_TABLE, VALUE_TABLE]
      end

      private

      def drop_tables
        execute("DROP TABLE IF EXISTS #{quote_identifier(VALUE_TABLE)}, #{quote_identifier(FIELD_TABLE)}, #{quote_identifier(ENTITY_TABLE)} CASCADE")
      end

      def value_rows_for(ids, fields)
        predicates = ["entity_id IN (#{Array(ids).map { |id| Integer(id) }.join(", ")})"]
        selected = projection_fields(fields)
        return [] if fields && selected.empty?

        predicates << "field_name IN (#{selected.map { |definition| quote(definition.name) }.join(", ")})" if fields
        select_all("SELECT entity_id, field_name, value_present, value_text FROM #{quote_identifier(VALUE_TABLE)} WHERE #{predicates.join(" AND ")}")
      end

      def text_predicate(definition, operator, raw_value, include_missing: false)
        field_name = quote(definition.name)
        exists = "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present)"
        normalized = canonical_value(definition, raw_value)
        cast = case definition.type
               when :integer then "CASE WHEN v.field_name = #{field_name} THEN v.value_text::bigint END"
               when :decimal then "CASE WHEN v.field_name = #{field_name} THEN v.value_text::numeric END"
               when :boolean then "CASE WHEN v.field_name = #{field_name} THEN v.value_text::boolean END"
               when :date then "CASE WHEN v.field_name = #{field_name} THEN v.value_text::date END"
               when :datetime then "CASE WHEN v.field_name = #{field_name} THEN v.value_text::timestamp END"
               else "v.value_text"
               end
        value_sql = quote(sql_literal_for(definition, normalized))
        case operator.to_sym
        when :eq
          if normalized.nil?
            "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text IS NULL)"
          elsif definition.type == :integer_array
            "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND CASE WHEN v.field_name = #{field_name} THEN v.value_text::jsonb END = #{quote(canonical_json(fixtures.json_value(definition, normalized)))}::jsonb)"
          elsif definition.type == :json
            "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND CASE WHEN v.field_name = #{field_name} THEN v.value_text::jsonb END = #{quote(canonical_json(fixtures.json_value(definition, normalized)))}::jsonb)"
          else
            "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND #{cast} = #{value_sql})"
          end
        when :gt, :gte, :lt, :lte
          op = { gt: ">", gte: ">=", lt: "<", lte: "<=" }.fetch(operator.to_sym)
          "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text IS NOT NULL AND #{cast} #{op} #{value_sql})"
        when :between
          bounds = raw_value.is_a?(Range) ? [raw_value.begin, raw_value.end] : Array(raw_value)
          raise ArgumentError, ":between expects two bounds" unless bounds.length == 2

          left = text_predicate(definition, :gte, bounds[0])
          right = text_predicate(definition, raw_value.is_a?(Range) && raw_value.exclude_end? ? :lt : :lte, bounds[1])
          "(#{left}) AND (#{right})"
        when :contains, :starts_with, :ends_with
          pattern = case operator.to_sym
                    when :contains then "%#{normalized}%"
                    when :starts_with then "#{normalized}%"
                    else "%#{normalized}"
                    end
          "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text ILIKE #{quote(pattern)})"
        when :any_eq
          element = Integer(raw_value)
          "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND CASE WHEN v.field_name = #{field_name} THEN v.value_text::jsonb END @> #{quote(canonical_json([element]))}::jsonb)"
        when :is_null
          if include_missing
            "NOT EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text IS NOT NULL)"
          else
            "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text IS NULL)"
          end
        when :is_not_null
          "EXISTS (SELECT 1 FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{field_name} AND v.value_present AND v.value_text IS NOT NULL)"
        else
          raise ArgumentError, "unsupported text EAV filter operator #{operator.inspect}"
        end
      end

      def text_sort_expression(definition)
        cast = case definition.type
               when :integer then "CASE WHEN v.field_name = #{quote(definition.name)} THEN v.value_text::bigint END"
               when :decimal then "CASE WHEN v.field_name = #{quote(definition.name)} THEN v.value_text::numeric END"
               when :date then "CASE WHEN v.field_name = #{quote(definition.name)} THEN v.value_text::date END"
               when :datetime then "CASE WHEN v.field_name = #{quote(definition.name)} THEN v.value_text::timestamp END"
               else "v.value_text"
               end
        "(SELECT #{cast} FROM #{quote_identifier(VALUE_TABLE)} v WHERE v.entity_id = e.id AND v.field_name = #{quote(definition.name)} AND v.value_text IS NOT NULL LIMIT 1)"
      end

      def select_ids_sql(predicate, order: "e.id ASC", limit: nil)
        sql = "SELECT e.id FROM #{quote_identifier(ENTITY_TABLE)} e WHERE #{predicate} ORDER BY #{order}"
        sql += " LIMIT #{Integer(limit)}" if limit
        sql
      end

      def select_value_ids(predicate, order: "e.id ASC", limit: nil)
        select_all(select_ids_sql(predicate, order: order, limit: limit)).map { |row| row.fetch("id").to_i }
      end

      def write_values(id, values)
        select_value("SELECT id FROM #{quote_identifier(ENTITY_TABLE)} WHERE id = #{Integer(id)}") || raise(ActiveRecord::RecordNotFound, "benchmark entity #{id} not found")
        values.each do |name, raw_value|
          definition = field(name)
          normalized = canonical_value(definition, raw_value)
          text = fixtures.text_value(definition, normalized)
          sql = <<~SQL
            INSERT INTO #{quote_identifier(VALUE_TABLE)} (entity_id, field_name, value_present, value_text)
            VALUES (#{Integer(id)}, #{quote(name)}, TRUE, #{quote(text)})
            ON CONFLICT (entity_id, field_name)
            DO UPDATE SET value_present = EXCLUDED.value_present, value_text = EXCLUDED.value_text
          SQL
          execute(sql)
        end
        execute("UPDATE #{quote_identifier(ENTITY_TABLE)} SET updated_at = #{quote(now)} WHERE id = #{Integer(id)}")
      end
    end

    # Friendly aliases for runners and README examples.
    TypedEav = TypedEAV
    Jsonb = JSONB
    JsonbIndexed = JSONBIndexed
    TextEav = TextEAV
    TypedEAVAdapter = TypedEAV
    JSONBAdapter = JSONB
    JSONBIndexedAdapter = JSONBIndexed
    TextEAVAdapter = TextEAV
  end

  TypedEAVAdapter = Adapters::TypedEAV unless const_defined?(:TypedEAVAdapter, false)
  TypedEavAdapter = Adapters::TypedEAV unless const_defined?(:TypedEavAdapter, false)
  JSONBAdapter = Adapters::JSONB unless const_defined?(:JSONBAdapter, false)
  JsonbAdapter = Adapters::JSONB unless const_defined?(:JsonbAdapter, false)
  JSONBIndexedAdapter = Adapters::JSONBIndexed unless const_defined?(:JSONBIndexedAdapter, false)
  JsonbIndexedAdapter = Adapters::JSONBIndexed unless const_defined?(:JsonbIndexedAdapter, false)
  TextEAVAdapter = Adapters::TextEAV unless const_defined?(:TextEAVAdapter, false)
  TextEavAdapter = Adapters::TextEAV unless const_defined?(:TextEavAdapter, false)
end
