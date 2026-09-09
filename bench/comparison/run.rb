#!/usr/bin/env ruby
# frozen_string_literal: true

benchmark_root = File.expand_path(__dir__)
$LOAD_PATH.unshift(benchmark_root)

require "optparse"
require_relative "runner"

DEFAULT_OUTPUT = File.expand_path("results/comparison", benchmark_root)

options = {
  profile: "smoke",
  rounds: 5,
  samples_per_round: 1,
  warmups: 1,
  seed: 12_345,
  statement_timeout_ms: 30_000,
  adapters: TypedEAVComparison::ADAPTER_NAMES,
  output: DEFAULT_OUTPUT,
  database_url: ENV.fetch("TYPED_EAV_BENCH_DATABASE_URL", ENV.fetch("DATABASE_URL", "postgresql:///postgres")),
  keep_database: false,
}

parser = OptionParser.new do |opts|
  opts.banner = "Usage: bench/comparison/run.rb [options]"
  opts.on("--profile NAME", TypedEAVComparison::PROFILES.keys, "Dataset profile (default: smoke)") { |value| options[:profile] = value }
  opts.on("--rounds N", Integer, "Measured rounds per workload (default: 5)") { |value| options[:rounds] = value }
  opts.on("--samples N", Integer, "Samples per adapter per round (default: 1)") { |value| options[:samples_per_round] = value }
  opts.on("--warmups N", Integer, "Warmup calls per workload (default: 1)") { |value| options[:warmups] = value }
  opts.on("--seed N", Integer, "Deterministic fixture seed (default: 12345)") { |value| options[:seed] = value }
  opts.on("--workloads LIST", "Comma-separated workload names") { |value| options[:workloads] = value.split(",").map(&:strip).reject(&:empty?) }
  opts.on("--adapters LIST", "Comma-separated adapters") { |value| options[:adapters] = value.split(",").map(&:strip).reject(&:empty?) }
  opts.on("--database-url URL", "Admin PostgreSQL URL (default: TYPED_EAV_BENCH_DATABASE_URL or local postgres)") { |value| options[:database_url] = value }
  opts.on("--statement-timeout-ms N", Integer, "PostgreSQL statement timeout (default: 30000)") { |value| options[:statement_timeout_ms] = value }
  opts.on("--output PATH", "Report basename or .json path") { |value| options[:output] = value }
  opts.on("--database-name NAME", "Validated disposable database name") { |value| options[:database_name] = value }
  opts.on("--keep-database", "Keep the disposable database for inspection") { options[:keep_database] = true }
  opts.on("-h", "--help", "Show this help") { puts opts; exit }
end

begin
  parser.parse!(ARGV)
  raise OptionParser::InvalidArgument, "rounds must be positive" unless options[:rounds].positive?
  raise OptionParser::InvalidArgument, "samples must be positive" unless options[:samples_per_round].positive?
  raise OptionParser::InvalidArgument, "warmups cannot be negative" if options[:warmups].negative?
  raise OptionParser::InvalidArgument, "statement timeout must be positive" unless options[:statement_timeout_ms].positive?
  raise OptionParser::InvalidArgument, "at least one adapter is required" if options[:adapters].empty?
  raise OptionParser::InvalidArgument, "at least one workload is required" if options.key?(:workloads) && options[:workloads].empty?

  TypedEAVComparison::Runner.new(options).run
rescue TypedEAVComparison::Runner::FailedRun => error
  warn error.message
  exit 1
rescue OptionParser::ParseError, ArgumentError => error
  warn error.message
  warn parser
  exit 2
end
