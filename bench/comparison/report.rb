# frozen_string_literal: true

require "fileutils"
require "json"

module Comparison
  module Report
    module_function

    def write(result, output)
      base = output.to_s
      base = base.sub(/\.json\z/i, "")
      FileUtils.mkdir_p(File.dirname(File.expand_path(base)))
      json_path = "#{base}.json"
      markdown_path = "#{base}.md"
      File.write(json_path, JSON.pretty_generate(result) << "\n")
      File.write(markdown_path, markdown(result))
      warn "wrote #{json_path}"
      warn "wrote #{markdown_path}"
      { json: json_path, markdown: markdown_path }
    end

    def markdown(result)
      lines = []
      lines << "# TypedEAV flexible schema comparison"
      lines << ""
      lines << "Status: `#{result.fetch("status", "incomplete")}`"
      if result["error"]
        lines << "Error: `#{result.dig("error", "class")}` — #{result.dig("error", "message")}"
      end
      lines << ""
      lines << "Profile: `#{result["profile"]}` · seed: `#{result["seed"]}` · PostgreSQL: `#{result.dig("environment", "postgres") || "not collected"}`"
      cleanup = result.fetch("cleanup", {})
      lines << "Cleanup: database `#{cleanup["database"] || "unknown"}`, dropped=`#{cleanup.fetch("dropped", false)}`, kept=`#{cleanup.fetch("kept", false)}`"
      lines << ""
      lines << "Headline timings include application serialization and decoding. Samples with errors or statement timeouts remain in the JSON artifact and are omitted from medians."
      lines << ""
      lines << "| Adapter | Workload | median (ms) | round range (ms) | ops/s | samples | errors/timeouts |"
      lines << "|---|---|---:|---:|---:|---:|---:|"
      grouped = result.fetch("workloads", []).flat_map do |workload|
        workload.fetch("observations", []).group_by { |observation| observation["adapter"] }.map do |adapter, observations|
          good = observations.select { |observation| observation["status"] == "ok" && observation["elapsed_ms"] }
          sorted = good.map { |observation| observation["elapsed_ms"] }.sort
          round_medians = good.group_by { |observation| observation["round"] }.values.filter_map do |round|
            values = round.map { |observation| observation["elapsed_ms"] }.compact.sort
            percentile(values, 0.50) unless values.empty?
          end.sort
          errors = observations.count { |observation| observation["status"] != "ok" }
          median = percentile(sorted, 0.50)
          [adapter, workload.fetch("name"), median, round_medians, median && (1_000.0 / median), good.length, errors]
        end
      end
      grouped.each do |adapter, workload, median, round_medians, throughput, samples, errors|
        round_range = if round_medians.empty?
                        "—"
                      else
                        "#{format_ms(round_medians.first)}–#{format_ms(round_medians.last)}"
                      end
        lines << "| #{adapter} | #{workload} | #{format_ms(median)} | #{round_range} | #{throughput ? format('%.1f', throughput) : '—'} | #{samples} | #{errors} |"
      end
      lines << ""
      lines << "## Storage"
      lines << ""
      lines << "| Adapter | Relation | heap bytes | index bytes | total bytes |"
      lines << "|---|---|---:|---:|---:|"
      result.fetch("storage", {}).each do |adapter, storage|
        tables = storage.fetch("tables", {})
        if tables.empty?
          lines << "| #{adapter} | — | — | — | — |"
        else
          tables.each do |table, sizes|
            lines << "| #{adapter} | #{table} | #{sizes["heap_bytes"] || sizes[:heap_bytes] || '—'} | #{sizes["index_bytes"] || sizes[:index_bytes] || '—'} | #{sizes["total_bytes"] || sizes[:total_bytes] || '—'} |"
          end
        end
      end
      lines << ""
      errors = result.fetch("errors", []) + result.fetch("workloads", []).filter_map { |workload| workload["error"] }
      if errors.any?
        lines << "## Errors and incomplete workloads"
        lines << ""
        errors.first(20).each { |error| lines << "- `#{error["phase"] || error["workload"] || error["class"]}`: #{error["message"]}" }
        lines << ""
      end
      lines << "## Environment"
      lines << ""
      environment = result.fetch("environment", {})
      lines << "- Ruby: `#{environment["ruby"]}`"
      lines << "- Rails: `#{environment["rails"]}`"
      lines << "- TypedEAV: `#{environment["typed_eav"]}`"
      lines << "- Database: `#{result.dig("database", "name")}`"
      lines << ""
      lines << "## Reproduction"
      lines << ""
      lines << "```sh"
      command = [
        "./bench/comparison/run.sh",
        "--profile", result["profile"].to_s,
        "--seed", result["seed"].to_s,
        "--rounds", result["rounds"].to_s,
        "--samples", result["samples_per_round"].to_s,
        "--warmups", result["warmups"].to_s,
        "--statement-timeout-ms", result["statement_timeout_ms"].to_s,
        "--adapters", Array(result["adapters"]).join(","),
      ]
      command += ["--workloads", Array(result["workloads_requested"]).join(",")] if result["workloads_requested"]&.any?
      lines << command.join(" ")
      lines << "```"
      lines << ""
      lines << "The JSON artifact is authoritative for raw samples, environment, indexes, plans, and retained errors."
      lines << ""
      lines.join("\n")
    end

    def percentile(values, quantile)
      return nil if values.empty?
      return values.first if values.length == 1

      rank = quantile * (values.length - 1)
      lower = values.fetch(rank.floor)
      upper = values.fetch(rank.ceil)
      lower + ((upper - lower) * (rank - rank.floor))
    end

    def format_ms(value)
      value ? format("%.3f", value) : "—"
    end
  end
end
