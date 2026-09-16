# frozen_string_literal: true

require "spec_helper"

RSpec.describe "partition definition rank arrays", type: :model do
  let(:definition_class) { Struct.new(:name, :scope, :parent_scope, keyword_init: true) }

  it "matches the original rank sort for mixed shapes and same-rank ordering" do
    definitions = %w[a b c d e f g h].map do |name|
      definition_class.new(name: name, scope: "tenant", parent_scope: "workspace")
    end
    definitions.push(
      definition_class.new(name: "collision", scope: nil, parent_scope: nil),
      definition_class.new(name: "collision", scope: nil, parent_scope: "orphan"),
      definition_class.new(name: "collision", scope: "tenant", parent_scope: nil),
      definition_class.new(name: "collision", scope: "tenant", parent_scope: "workspace"),
      definition_class.new(name: "same_rank", scope: "tenant", parent_scope: nil),
      definition_class.new(name: "same_rank", scope: "tenant", parent_scope: nil),
      definition_class.new(name: "orphan_over_global", scope: nil, parent_scope: "orphan"),
      definition_class.new(name: "orphan_over_global", scope: nil, parent_scope: nil),
      definition_class.new(name: "scope_over_orphan", scope: "tenant", parent_scope: nil),
      definition_class.new(name: "scope_over_orphan", scope: nil, parent_scope: "orphan"),
    )

    expected = legacy_definitions_by_name(definitions)
    actual = TypedEAV::Partition.definitions_by_name(definitions)

    expect(actual).to eq(expected)
    expect(actual.keys).to eq(expected.keys)
    expect(actual.fetch("collision")).to equal(expected.fetch("collision"))
    expect(actual.fetch("same_rank")).to equal(expected.fetch("same_rank"))
    expect(actual.fetch("orphan_over_global")).to equal(expected.fetch("orphan_over_global"))
    expect(actual.fetch("scope_over_orphan")).to equal(expected.fetch("scope_over_orphan"))
    expect(actual.values.map(&:object_id)).to eq(expected.values.map(&:object_id))
  end

  it "preserves the original order and objects for eight global definitions" do
    definitions = %w[a b c d e f g h].map do |name|
      definition_class.new(name: name, scope: nil, parent_scope: nil)
    end

    expected = legacy_definitions_by_name(definitions)
    actual = TypedEAV::Partition.definitions_by_name(definitions)

    expect(actual.keys).to eq(expected.keys)
    expect(actual.values.map(&:object_id)).to eq(expected.values.map(&:object_id))
  end

  private

  def legacy_definitions_by_name(definitions)
    sorted = definitions.to_a.sort_by do |definition|
      [definition.scope.nil? ? 0 : 1, definition.parent_scope.nil? ? 0 : 1]
    end
    sorted.index_by(&:name)
  end
end
