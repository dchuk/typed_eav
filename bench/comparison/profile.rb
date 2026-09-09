#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "runner"
require "stackprof"

module Comparison
  # Diagnostic only: CPU sampling and SQL notifications are never enabled in
  # the comparison runner. Fixtures, cleanup, and logical checks are shared.
  class ProfileRunner < Runner
    CASES = %w[read_page read_page_selected create update_multi batch_update].freeze

    def run_workloads!
      @result["benchmark"] = "typed_eav_operation_profile"
      @result["profiler"] = { "name" => "stackprof", "version" => StackProf::VERSION, "mode" => "cpu", "interval_us" => 1000 }
      @result["profiles"] = {}
      adapter = @adapters.fetch("typed_eav")
      specs = workload_specs.select { |spec| CASES.include?(spec[:name]) }
      specs += specs.select { |spec| %w[create update_multi batch_update].include?(spec[:name]) }.map do |spec|
        spec.merge(name: "#{spec[:name]}_public_alternative", alternative: true)
      end
      specs.each do |spec|
        warn "Profiling #{spec[:name]}"
        reset_for_write!(adapter, spec)
        method = spec.fetch(:method)
        arguments = spec.fetch(:arguments)
        dispatch = lambda do |index|
          args = arguments_for_sample(arguments, method, round: 1, sample: index)
          [args, profile_invoke(adapter, spec, args)]
        end
        dispatch.call(0) # warmup, outside either measurement pass
        plain = 5.times.map do |index|
          before = GC.stat
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          args, value = dispatch.call(index + 1)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          after = GC.stat
          verify_observation!(adapter, method, args, value)
          { "elapsed_ms" => elapsed * 1000, "allocated_objects" => after[:total_allocated_objects] - before[:total_allocated_objects] }
        end

        queries = Hash.new { |hash, key| hash[key] = { "calls" => 0, "cached" => 0, "duration_ms" => 0.0 } }
        instantiated = Hash.new(0)
        sql_token = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
          next if event.payload[:name] == "SCHEMA"
          key = event.payload[:sql].gsub(/\$\d+/, "?").gsub(/\b\d+\b/, "?")
          entry = queries[key]
          entry[event.payload[:cached] ? "cached" : "calls"] += 1
          entry["duration_ms"] += event.duration
        end
        model_token = ActiveSupport::Notifications.subscribe("instantiation.active_record") do |event|
          instantiated[event.payload[:class_name]] += event.payload[:record_count]
        end
        calls = 0
        final = nil
        begin
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          profile = StackProf.run(mode: :cpu, interval: 1000, raw: true) do
            loop do
              final = dispatch.call(calls + 6)
              calls += 1
              break if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= 2 || calls >= 1000
            end
          end
          wall_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        ensure
          ActiveSupport::Notifications.unsubscribe(sql_token)
          ActiveSupport::Notifications.unsubscribe(model_token)
        end
        verify_observation!(adapter, method, *final)
        basename = options.fetch(:output).sub(/\.json\z/, "")
        FileUtils.mkdir_p(File.dirname(basename))
        dump = "#{basename}-#{spec[:name]}.dump"
        File.binwrite(dump, Marshal.dump(profile))
        frames = profile.fetch(:frames).values.map do |frame|
          frame.slice(:name, :file, :line, :samples, :total_samples)
        end
        @result["profiles"][spec[:name]] = {
          "uninstrumented" => plain,
          "profiled_calls" => calls, "profiled_wall_ms" => wall_ms,
          "cpu_samples" => profile[:samples], "missed_samples" => profile[:missed_samples],
          "gc_samples" => profile[:gc_samples], "dump" => dump,
          "sql" => queries.sort_by { |_, entry| -entry["duration_ms"] }.to_h,
          "instantiated_records" => instantiated,
          "top_self" => frames.sort_by { |frame| -frame.fetch(:samples, 0) }.first(25),
          "top_inclusive" => frames.sort_by { |frame| -frame.fetch(:total_samples, 0) }.first(40),
        }
      end
    end

    def collect_diagnostics!; end # The profile pass already records SQL.

    def profile_invoke(adapter, spec, args)
      return invoke(adapter, spec[:method], args) unless spec[:alternative]

      values = args.fetch(:attrs)
      if spec[:method] == :batch_update!
        hosts = Entity.where(id: args.fetch(:ids)).includes(:typed_values).to_a
        result = Entity.bulk_set_typed_eav_values(hosts, values, version_grouping: :none)
        raise "preloaded semantic batch failed" unless result[:errors_by_record].empty?
        return result[:successes].length
      end
      record = if spec[:method] == :create!
                 Entity.new(id: Entity.maximum(:id).to_i + 1)
               else
                 Entity.find(args.fetch(:id))
               end
      # Both alternatives are existing public APIs: callbacks and validations
      # still run; only assignment/preloading changes, not production gem code.
      record.typed_eav_attributes = values.map { |name, value| { name: name.to_s, value: value } }
      record.save!
      record.id
    end
  end
end

if $PROGRAM_NAME == __FILE__
  opts = {
    profile: "standard", rounds: 1, samples_per_round: 5, warmups: 1, seed: 12345,
    statement_timeout_ms: 30000, adapters: ["typed_eav"],
    database_url: ENV.fetch("TYPED_EAV_BENCH_DATABASE_URL", "postgresql:///postgres"),
    output: File.expand_path("results/profile-standard", __dir__),
  }
  OptionParser.new do |parser|
    parser.on("--profile NAME", Comparison::PROFILES.keys) { |value| opts[:profile] = value }
    parser.on("--output PATH") { |value| opts[:output] = value }
    parser.on("--database-url URL") { |value| opts[:database_url] = value }
  end.parse!
  result = Comparison::ProfileRunner.new(opts).run
  lines = ["# TypedEAV operation profiles", "", "Dataset: #{opts[:profile]}; CPU sampling is separate from comparison timings.", "",
           "| Operation | Median ms (without instrumentation) | Median allocations | Uncached SQL statements per profiled operation |", "|---|---:|---:|---:|"]
  result.fetch("profiles").each do |name, profile|
    median = ->(key) { profile["uninstrumented"].map { |row| row[key] }.sort[2] }
    sql_calls = profile["sql"].values.sum { |row| row["calls"] }.fdiv(profile["profiled_calls"])
    lines << "| #{name} | #{format('%.3f', median.call('elapsed_ms'))} | #{median.call('allocated_objects')} | #{format('%.1f', sql_calls)} |"
  end
  lines += ["", "SQL counts include transaction statements; cached events are separate in JSON. Inclusive CPU frames overlap and must not be summed. Public alternatives preserve normal saves and callbacks; equivalence here covers the fixture workload, not every gem feature.", ""]
  File.write(opts[:output].sub(/\.json\z/, "") + ".md", lines.join("\n"))
end
