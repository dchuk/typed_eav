# frozen_string_literal: true

# A deliberately small benchmark driver. The adapters own storage and query
# details; this file owns the protocol, timing, database isolation, and
# evidence collection so every contender gets the same exercise.

require "active_record"
require "active_support/notifications"
require "date"
require "digest"
require "etc"
require "fileutils"
require "json"
require "optparse"
require "securerandom"
require "shellwords"
require "socket"
require "uri"

require_relative "fixtures"
require_relative "report"
require_relative "verification"

module Comparison
  PROFILES = {
    "smoke" => { entities: 1_000, fields: 20 },
    "standard" => { entities: 100_000, fields: 20 },
    "wide" => { entities: 100_000, fields: 100 },
  }.freeze

  ADAPTER_NAMES = %w[typed_eav jsonb jsonb_indexed text_eav].freeze
  ENTITY_TABLE = "comparison_entities"
  ENTITY_TYPE = "Comparison::Entity"

  class Runner
    class FailedRun < StandardError; end

    include Verification

    attr_reader :options

    def initialize(options)
      @options = options
      @profile_name = options.fetch(:profile)
      @profile = PROFILES.fetch(@profile_name) do
        raise ArgumentError, "unknown profile #{@profile_name.inspect}; choose #{PROFILES.keys.join(", ")}"
      end
      @seed = options.fetch(:seed)
      @adapter_names = options.fetch(:adapters, ADAPTER_NAMES)
      raise ArgumentError, "at least one adapter is required" if @adapter_names.empty?
      unknown = @adapter_names - ADAPTER_NAMES
      raise ArgumentError, "unknown adapter(s): #{unknown.join(", ")}" unless unknown.empty?

      @database_name = options.fetch(:database_name) { disposable_database_name }
      validate_database_name!(@database_name)
      @database_url = options.fetch(:database_url)
      @keep_database = options.fetch(:keep_database, false)
      @database_created = false
      @database_dropped = false
      @started_at = Time.now.utc
      @result = base_result
    end

    def run
      create_database!
      connect_target!
      boot_target!
      prepare_schema!
      load_fixtures!
      @result["storage"] = @adapters.transform_values { |adapter| json_safe(adapter.storage) }
      @result["storage_phase"] = "loaded baseline before measured writes"
      run_workloads!
      collect_diagnostics!
      collect_environment!
      @result["status"] = run_status
      finalize_cleanup!
      @result["status"] = "failed" unless @result.fetch("cleanup", {}).fetch("error", nil).nil?
      @result["finished_at"] = Time.now.utc.iso8601(6)
      Report.write(@result, options.fetch(:output))
      raise FailedRun, "benchmark recorded errors or timeouts; inspect the JSON artifact" if @result["status"] != "ok"
      @result
    rescue Exception => error # rubocop:disable Lint/RescueException
      @result["error"] = error_payload(error)
      @result["status"] = "failed"
      finalize_cleanup!
      @result["finished_at"] = Time.now.utc.iso8601(6)
      begin
        Report.write(@result, options.fetch(:output))
      rescue StandardError => report_error
        warn "could not write failure report: #{report_error.message}"
      end
      raise
    ensure
      finalize_cleanup! unless @cleanup_finalized
    end

    private

    def base_result
      {
        "schema_version" => 1,
        "benchmark" => "typed_eav_flexible_schema_comparison",
        "profile" => @profile_name,
        "profile_parameters" => @profile,
        "seed" => @seed,
        "rounds" => options.fetch(:rounds),
        "samples_per_round" => options.fetch(:samples_per_round),
        "warmups" => options.fetch(:warmups),
        "statement_timeout_ms" => options.fetch(:statement_timeout_ms),
        "adapters" => @adapter_names,
        "workloads_requested" => options[:workloads],
        "started_at" => @started_at.iso8601(6),
        "database" => { "name" => @database_name },
        "workloads" => [],
        "storage" => {},
        "diagnostics" => {},
        "environment" => {},
        "errors" => [],
      }
    end

    def disposable_database_name
      suffix = SecureRandom.hex(6)
      "typed_eav_comparison_#{Process.pid}_#{suffix}"
    end

    def validate_database_name!(name)
      return if name.match?(/\Atyped_eav_comparison_[a-z0-9_]+\z/)

      raise ArgumentError, "database name must use the typed_eav_comparison_ prefix"
    end

    def create_database!
      @admin_config = database_config(@database_url, database: "postgres")
      ActiveRecord::Base.establish_connection(@admin_config)
      admin = ActiveRecord::Base.connection
      if admin.select_value("SELECT 1 FROM pg_database WHERE datname = #{admin.quote(@database_name)}")
        raise "refusing to reuse existing disposable database #{@database_name}"
      end

      admin.execute("CREATE DATABASE #{quote_identifier(@database_name)}")
      @database_created = true
      admin.disconnect!
    end

    def connect_target!
      @target_config = database_config(@database_url, database: @database_name)
      ActiveRecord::Base.establish_connection(@target_config)
      configure_target_session!
    end

    def configure_target_session!
      ActiveRecord::Base.connection.execute("SET statement_timeout = #{@statement_timeout_ms = Integer(options.fetch(:statement_timeout_ms))}")
      ActiveRecord::Base.connection.execute("SET application_name = 'typed_eav_comparison'")
    end

    def disconnect_target!
      return unless ActiveRecord::Base.connected?

      ActiveRecord::Base.connection_pool.disconnect!
    rescue ActiveRecord::ConnectionNotEstablished, PG::Error
      nil
    end

    def drop_database!
      return unless @admin_config && @database_created

      ActiveRecord::Base.establish_connection(@admin_config)
      ActiveRecord::Base.connection.execute("DROP DATABASE IF EXISTS #{quote_identifier(@database_name)} WITH (FORCE)")
      ActiveRecord::Base.connection_pool.disconnect!
      @database_created = false
      @database_dropped = true
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid, PG::Error => error
      warn "could not drop #{@database_name}: #{error.message}"
      @result["cleanup"] = { "database" => @database_name, "dropped" => false, "kept" => false, "error" => error_payload(error) }
    end

    def finalize_cleanup!
      return if @cleanup_finalized

      disconnect_target!
      drop_database! unless @keep_database
      @result["cleanup"] ||= {
        "database" => @database_name,
        "created" => @database_created || @database_dropped,
        "dropped" => @database_dropped,
        "kept" => @keep_database,
      }
      @cleanup_finalized = true
    end

    def boot_target!
      # Loading the engine through a tiny Rails application gives the gem its
      # normal Active Record hooks without loading the dummy app or its test
      # database configuration.
      require "rails"
      require "active_record/railtie"
      require "typed_eav"
      return if defined?(@rails_benchmark_application)

      app_class = Class.new(Rails::Application)
      app_class.config.eager_load = false
      app_class.config.root = File.expand_path("../..", __dir__)
      previous_database_url = ENV["DATABASE_URL"]
      ENV["DATABASE_URL"] = target_database_url
      app_class.initialize!
      @rails_benchmark_application = app_class

      Comparison.const_set(:Entity, Class.new(ActiveRecord::Base)) unless Comparison.const_defined?(:Entity, false)
      Entity.table_name = ENTITY_TABLE
      Entity.has_typed_eav
      ActiveRecord::Base.establish_connection(@target_config)
      configure_target_session!
    ensure
      ENV["DATABASE_URL"] = previous_database_url
    end

    def prepare_schema!
      migration_path = File.expand_path("../../db/migrate", __dir__)
      context = ActiveRecord::MigrationContext.new([migration_path])
      previous_verbose = ActiveRecord::Migration.verbose
      ActiveRecord::Migration.verbose = false
      begin
        context.migrate
      ensure
        ActiveRecord::Migration.verbose = previous_verbose
      end

      connection = ActiveRecord::Base.connection
      unless connection.data_source_exists?(ENTITY_TABLE)
        connection.create_table ENTITY_TABLE do |table|
          table.timestamps null: false
        end
      end
      connection.execute("TRUNCATE #{quote_identifier(ENTITY_TABLE)} RESTART IDENTITY")
      connection.execute(<<~SQL.squish)
        INSERT INTO #{quote_identifier(ENTITY_TABLE)} (id, created_at, updated_at)
        SELECT id, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        FROM generate_series(1, #{@profile.fetch(:entities)}) AS ids(id)
      SQL
      sequence = connection.select_value("SELECT pg_get_serial_sequence(#{connection.quote(ENTITY_TABLE)}, 'id')")
      connection.execute("SELECT setval(#{connection.quote(sequence)}, #{@profile.fetch(:entities)}, true)") if sequence
    end

    def load_fixtures!
      require "json_schemer"
      require_relative "adapters"
      @fixtures = Fixtures.new(
        entity_count: @profile.fetch(:entities),
        field_count: @profile.fetch(:fields),
        seed: @seed,
      )

      @adapters = @adapter_names.to_h do |name|
        adapter = AdapterRegistry.build(name, connection: ActiveRecord::Base.connection, fixtures: @fixtures)
        adapter.setup!
        adapter.load!(@fixtures)
        [name, adapter]
      end
      verify_loaded_data!
    end

    def run_workloads!
      specs = workload_specs
      requested = options[:workloads]
      raise ArgumentError, "at least one workload is required" if requested && requested.empty?
      specs = specs.select { |spec| requested.include?(spec.fetch(:name).to_s) } if requested && !requested.empty?
      raise ArgumentError, "no workloads matched --workloads" if specs.empty?

      specs.each do |spec|
        run_workload(spec)
      end
    end

    def run_status
      failed_samples = @result.fetch("workloads").sum do |workload|
        workload.fetch("observations", []).count { |observation| observation["status"] != "ok" }
      end
      @result.fetch("errors").empty? && failed_samples.zero? ? "ok" : "failed"
    end

    def workload_specs
      unless @fixtures.respond_to?(:workload_specs)
        raise "Fixtures must expose workload_specs; each spec has :name, :method, and :arguments"
      end

      Array(@fixtures.workload_specs).map { |spec| symbolize_keys(spec) }
    end

    def run_workload(spec)
      name = spec.fetch(:name).to_s
      method = spec.fetch(:method).to_sym
      arguments = symbolize_keys(spec.fetch(:arguments, {}))
      record = {
        "name" => name,
        "method" => method.to_s,
        "arguments" => json_safe(arguments),
        "observations" => [],
      }

      reset_for_write!(@adapters.fetch(@adapter_names.first), spec) if spec[:write]
      @adapter_names.drop(1).each { |adapter_name| reset_for_write!(@adapters.fetch(adapter_name), spec) } if spec[:write]

      (1..options.fetch(:rounds)).each do |round|
        @adapter_names.rotate(round - 1).each do |adapter_name|
          adapter = @adapters.fetch(adapter_name)
          options.fetch(:samples_per_round).times do |sample_index|
            if round == 1 && sample_index.zero?
              warmup(adapter, method, arguments, round: round, sample: sample_index + 1)
            end
            sample_arguments = arguments_for_sample(arguments, method, round: round, sample: sample_index + 1)
            observation = measure(adapter_name, adapter, method, sample_arguments, round: round, sample: sample_index + 1)
            observation["workload"] = name
            record["observations"] << observation
          end
        end
      end
      @result["workloads"] << record
    rescue StandardError => error
      payload = error_payload(error).merge("workload" => name)
      @result.fetch("errors") << payload
      record["error"] = payload
      @result["workloads"] << record
    end

    def reset_for_write!(adapter, spec)
      return unless spec[:write]
      return unless adapter.respond_to?(:reset_records!)

      ids = workload_specs.flat_map do |workload|
        args = workload.fetch(:arguments, {})
        Array(args[:ids]) + Array(args[:id])
      end.uniq
      adapter.reset_records!(ids)
    rescue StandardError => error
      @result.fetch("errors") << error_payload(error).merge("adapter" => adapter_name(adapter), "phase" => "reset")
      raise
    end

    def warmup(adapter, method, arguments, round:, sample:)
      return unless options.fetch(:warmups).positive?

      options.fetch(:warmups).times do
        invoke(adapter, method, arguments_for_sample(arguments, method, round: round, sample: sample, warmup: true))
      end
    end

    def arguments_for_sample(arguments, method, round:, sample:, warmup: false)
      return arguments unless write_method?(method)
      return arguments if method.to_sym == :create!

      offset = ((round - 1) * options.fetch(:samples_per_round)) + sample + (warmup ? -1 : 0)
      copy = arguments.dup
      attrs = arguments.fetch(:attrs).dup
      attrs = attrs.to_h do |name, value|
        definition = @fixtures.field(name)
        [name, write_variant(definition, value, offset)]
      end
      copy[:attrs] = attrs
      copy
    end

    def write_variant(definition, value, offset)
      case definition.type
      when :integer then Integer(value) + offset
      when :decimal then BigDecimal(value.to_s) + (BigDecimal("0.01") * offset)
      when :boolean then offset.even? ? !!value : !value
      when :text then "#{value}-#{offset}"
      when :date then (value.is_a?(Date) ? value : Date.iso8601(value.to_s)) + offset
      when :datetime
        base = value.respond_to?(:utc) ? value.utc : Time.iso8601(value.to_s).utc
        base + offset
      when :integer_array then Array(value).map { |item| item.to_i + offset }
      when :json then value.merge("rank" => value.fetch("rank", 0).to_i + offset)
      else value
      end
    end

    def measure(name, adapter, method, arguments, round:, sample:)
      ActiveRecord::Base.connection.clear_query_cache if ActiveRecord::Base.connection.respond_to?(:clear_query_cache)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      value = invoke(adapter, method, arguments)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      verify_observation!(adapter, method, arguments, value)
      observation = {
        "adapter" => name,
        "round" => round,
        "sample" => sample,
        "status" => "ok",
        "elapsed_ms" => elapsed * 1_000.0,
        "result_digest" => digest_value(value),
        "result_size" => result_size(value),
      }
      observation["result"] = json_safe(value) if write_method?(method)
      observation
    rescue StandardError => error
      {
        "adapter" => name,
        "round" => round,
        "sample" => sample,
        "status" => statement_timeout?(error) ? "timeout" : "error",
        "elapsed_ms" => nil,
        "error" => error_payload(error),
      }
    end

    def invoke(adapter, method, arguments)
      case method.to_sym
      when :read_one
        adapter.read_one(arguments.fetch(:id), fields: arguments[:fields])
      when :read_page
        adapter.read_page(arguments.fetch(:ids), fields: arguments[:fields])
      when :filter
        adapter.filter(arguments.fetch(:spec))
      when :sort
        adapter.sort(limit: arguments.fetch(:limit, 100))
      when :create!
        adapter.create!(arguments.fetch(:attrs))
      when :update!
        adapter.update!(arguments.fetch(:id), arguments.fetch(:attrs))
      when :batch_update!
        adapter.batch_update!(arguments.fetch(:ids), arguments.fetch(:attrs))
      else
        raise ArgumentError, "unsupported adapter operation #{method.inspect}"
      end
    end

    def write_method?(method)
      method.to_s.match?(/\A(create|update|batch_update)/)
    end

    def adapter_name(adapter)
      @adapters.find { |_name, instance| instance.equal?(adapter) }&.first
    end

    def collect_diagnostics!
      @adapters.each do |name, adapter|
        diagnostic = adapter.respond_to?(:diagnostic_queries) ? adapter.diagnostic_queries : {}
        diagnostic = { "queries" => diagnostic } if diagnostic.is_a?(Array)
        diagnostic = stringify_keys(diagnostic || {})
        diagnostic["sql_counts"] = diagnostic_sql_counts(adapter)
        diagnostic["explain"] = explain_queries(diagnostic.fetch("queries", diagnostic))
        @result.fetch("diagnostics")[name] = diagnostic
      rescue StandardError => error
        @result.fetch("errors") << error_payload(error).merge("adapter" => name, "phase" => "diagnostics")
      end
    end

    def diagnostic_sql_counts(adapter)
      specs = workload_specs
      specs = specs.select { |spec| options[:workloads].include?(spec.fetch(:name).to_s) } if options[:workloads]
      specs.group_by { |spec| spec.fetch(:method).to_sym }.each_with_object({}) do |(method, group), counts|
        spec = group.first
        reset_for_write!(adapter, spec)
        count = 0
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_event, _start, _finish, _id, payload|
          count += 1 unless payload[:name].to_s == "SCHEMA"
        end
        invoke(adapter, method, symbolize_keys(spec.fetch(:arguments, {})))
        counts[method.to_s] = count
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
      end
    end

    def explain_queries(queries)
      return {} unless queries.is_a?(Hash)

      queries.each_with_object({}) do |(name, sql), explained|
        next unless sql.is_a?(String)
        next unless sql.lstrip.match?(/\A(?:SELECT|WITH|INSERT|UPDATE|DELETE)/i)
        next if sql.include?("$")

        begin
          result = ActiveRecord::Base.connection.select_value(
            "EXPLAIN (ANALYZE, BUFFERS, WAL, SETTINGS, TIMING OFF, FORMAT JSON) #{sql}",
          )
          explained[name] = JSON.parse(result)
        rescue ActiveRecord::StatementInvalid => error
          explained[name] = { "error" => error_payload(error) }
        end
      end
    end

    def collect_environment!
      connection = ActiveRecord::Base.connection
      pg_version = connection.select_value("SELECT version()")
      settings = %w[shared_buffers work_mem random_page_cost effective_cache_size fsync synchronous_commit jit timezone server_version_num statement_timeout].to_h do |setting|
        [setting, connection.select_value("SHOW #{setting}")]
      end
      @result["environment"] = {
        "ruby" => RUBY_DESCRIPTION,
        "rails" => Rails.version,
        "active_record" => ActiveRecord::VERSION::STRING,
        "typed_eav" => TypedEAV::VERSION,
        "postgres" => pg_version,
        "settings" => settings,
        "locale" => connection.select_one("SELECT datcollate, datctype FROM pg_database WHERE datname = current_database()"),
        "database_url" => redacted_database_url,
        "git_revision" => git_revision,
        "git_dirty" => !`git -C #{Shellwords.escape(File.expand_path("../..", __dir__))} status --porcelain 2>/dev/null`.strip.empty?,
        "dependencies" => Gem.loaded_specs.values.sort_by(&:name).to_h { |gem| [gem.name, gem.version.to_s] },
        "source_sha256" => source_digest,
        "host" => {
          "platform" => RUBY_PLATFORM,
          "hostname" => (Socket.gethostname rescue nil),
          "cpu_count" => (Etc.nprocessors rescue nil),
          "memory_bytes" => host_memory_bytes,
        },
        "indexes" => catalog_indexes,
        "relations" => relation_sizes,
      }
    rescue StandardError => error
      @result.fetch("errors") << error_payload(error).merge("phase" => "environment")
    end

    def catalog_indexes
      ActiveRecord::Base.connection.select_all(<<~SQL.squish).to_a
        SELECT schemaname, tablename, indexname, indexdef
        FROM pg_indexes
        WHERE schemaname = ANY (current_schemas(false))
          AND (tablename LIKE 'typed_eav_%' OR tablename LIKE 'comparison_%')
        ORDER BY tablename, indexname
      SQL
    end

    def relation_sizes
      ActiveRecord::Base.connection.select_all(<<~SQL.squish).to_a
        SELECT relname AS name,
               pg_total_relation_size(quote_ident(relname)::regclass) AS bytes
        FROM pg_class
        WHERE relnamespace = ANY (current_schemas(false)::regnamespace[])
          AND relkind IN ('r', 'm')
          AND (relname LIKE 'typed_eav_%' OR relname LIKE 'comparison_%')
        ORDER BY relname
      SQL
    rescue ActiveRecord::StatementInvalid
      []
    end

    def redacted_database_url
      uri = URI.parse(@database_url)
      uri.password = "[redacted]" if uri.password
      uri.to_s.sub(%r{/\z}, "/#{@database_name}")
    rescue URI::InvalidURIError
      "[unparseable]"
    end

    def target_database_url
      uri = URI.parse(@database_url)
      uri.path = "/#{@database_name}"
      if uri.query
        query = URI.decode_www_form(uri.query).reject { |key, _| %w[database dbname].include?(key) }
        uri.query = query.empty? ? nil : URI.encode_www_form(query)
      end
      uri.to_s
    rescue URI::InvalidURIError
      @database_url
    end

    def git_revision
      `git -C #{Shellwords.escape(File.expand_path("../..", __dir__))} rev-parse HEAD 2>/dev/null`.strip
    rescue StandardError
      nil
    end

    def source_digest
      root = File.expand_path("../..", __dir__)
      digest = Digest::SHA256.new
      Dir.glob("{app,lib,db}/**/*.rb", base: root).concat(
        Dir.glob("bench/comparison/*.{rb,lock}", base: root),
      ).sort.each do |path|
        digest << path << "\0" << File.binread(File.join(root, path)) << "\0"
      end
      digest.hexdigest
    end

    def host_memory_bytes
      if RUBY_PLATFORM.include?("darwin")
        Integer(`sysctl -n hw.memsize 2>/dev/null`.strip)
      elsif File.file?("/proc/meminfo")
        line = File.foreach("/proc/meminfo").find { |entry| entry.start_with?("MemTotal:") }
        line && line.split[1].to_i * 1_024
      end
    rescue ArgumentError, TypeError
      nil
    end

    def database_config(url, database:)
      uri = URI.parse(url)
      config = {
        adapter: "postgresql",
        database: database,
        host: uri.host,
        port: uri.port,
        username: uri.user && URI.decode_www_form_component(uri.user),
        password: uri.password && URI.decode_www_form_component(uri.password),
      }
      if uri.query
        URI.decode_www_form(uri.query).each do |key, value|
          next if key.to_s == "database" || key.to_s == "dbname"

          config[key.to_sym] = value
        end
      end
      config.compact
    rescue URI::InvalidURIError => error
      raise ArgumentError, "invalid PostgreSQL URL: #{error.message}"
    end

    def quote_identifier(identifier)
      %Q{"#{identifier.to_s.gsub('"', '""')}"}
    end

    def statement_timeout?(error)
      error.message.include?("statement timeout") || error.respond_to?(:cause) && error.cause&.message.to_s.include?("statement timeout")
    end

    def error_payload(error)
      {
        "class" => error.class.name,
        "message" => error.message,
        "sqlstate" => (error.result.error_field(PG::Result::PG_DIAG_SQLSTATE) rescue nil),
        "backtrace" => Array(error.backtrace).first(8),
      }.compact
    end

    def digest_value(value)
      Digest::SHA256.hexdigest(Marshal.dump(json_safe(value)))
    rescue TypeError
      Digest::SHA256.hexdigest(value.inspect)
    end

    def result_size(value)
      case value
      when Array then value.length
      when Hash then value.length
      else value.nil? ? 0 : 1
      end
    end

    def symbolize_keys(value)
      case value
      when Hash
        value.to_h { |key, item| [key.to_sym, symbolize_keys(item)] }
      when Array then value.map { |item| symbolize_keys(item) }
      else value
      end
    end

    def stringify_keys(value)
      case value
      when Hash
        value.to_h { |key, item| [key.to_s, stringify_keys(item)] }
      when Array then value.map { |item| stringify_keys(item) }
      else value
      end
    end

    def json_safe(value)
      case value
      when Hash then value.to_h { |key, item| [key.to_s, json_safe(item)] }
      when Array then value.map { |item| json_safe(item) }
      when Date, Time, DateTime then value.iso8601
      when BigDecimal then value.to_s("F")
      else value
      end
    end
  end

  module AdapterRegistry
    module_function

    def build(name, connection:, fixtures:)
      registry = if defined?(Comparison::Adapters::REGISTRY)
                   Comparison::Adapters::REGISTRY
                 elsif defined?(Comparison::ADAPTERS)
                   Comparison::ADAPTERS
                 end
      klass = registry && (registry[name.to_s] || registry[name.to_sym])
      klass ||= constant_for(name)
      raise "no adapter registered for #{name.inspect}" unless klass

      klass.new(connection: connection, fixtures: fixtures)
    end

    def constant_for(name)
      camel = {
        "typed_eav" => "TypedEAV",
        "jsonb" => "JSONB",
        "jsonb_indexed" => "JSONBIndexed",
        "text_eav" => "TextEAV",
      }.fetch(name.to_s) { name.split("_").map(&:capitalize).join }
      candidates = [
        "Comparison::Adapters::#{camel}",
        "Comparison::#{camel}Adapter",
      ]
      candidates.filter_map do |candidate|
        candidate.split("::").reject(&:empty?).inject(Object) { |parent, part| parent.const_get(part) }
      rescue NameError
        nil
      end.first
    end
  end
end

TypedEAVComparison = Comparison unless defined?(TypedEAVComparison)
