# frozen_string_literal: true

require "spec_helper"

# Preserve relation composition discovered while evaluating a set-wise sort
# experiment. In particular, grouping added after typed ordering must remain
# valid; that compatibility requirement rules out the experimental join.
RSpec.describe "typed scalar ordering composition", :aggregate_failures, type: :model do
  def create_value(entity, field, value)
    TypedEAV::Value.create!(entity: entity, field: field, value: value)
  end

  describe "repeated typed ordering" do
    let!(:score_field) { create(:integer_field, name: "score", entity_type: "Contact") }
    let!(:rank_field) { create(:integer_field, name: "rank", entity_type: "Contact") }
    let!(:first) { create(:contact, name: "First") }
    let!(:second) { create(:contact, name: "Second") }
    let!(:third) { create(:contact, name: "Third") }

    before do
      create_value(first, score_field, 20)
      create_value(second, score_field, 10)
      create_value(first, rank_field, 1)
      create_value(second, rank_field, 3)
      create_value(third, rank_field, 2)
    end

    it "keeps one result per host when the same field is ordered repeatedly" do
      relation = Contact.where(id: [first.id, second.id, third.id])
                        .order_typed_eav("score", scope: nil)
                        .order_typed_eav("score", direction: :desc, scope: nil)

      expect(relation.map(&:id)).to eq([first.id, second.id, third.id])
      expect(relation.map(&:id).uniq).to eq(relation.map(&:id))
    end

    it "replaces the prior typed ordering when a different field is requested" do
      relation = Contact.where(id: [first.id, second.id, third.id])
                        .order_typed_eav("score", scope: nil)
                        .order_typed_eav("rank", direction: :desc, scope: nil)

      expect(relation.map(&:id)).to eq([second.id, third.id, first.id])
      expect(relation.map(&:id).uniq).to eq(relation.map(&:id))
    end
  end

  describe "caller relation composition" do
    let!(:score_field) { create(:integer_field, name: "score", entity_type: "Contact") }
    let!(:first) { create(:contact, name: "First") }
    let!(:second) { create(:contact, name: "Second") }
    let!(:unrelated) { create(:contact, name: "Unrelated") }

    before do
      create_value(first, score_field, 20)
      create_value(second, score_field, 10)
    end

    it "preserves a normal caller join while applying typed ordering" do
      relation = Contact.joins(:typed_values)
                        .where(typed_eav_values: { field_id: score_field.id })
                        .order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
      expect(relation).not_to include(unrelated)
    end

    it "keeps caller columns unambiguous" do
      relation = Contact.joins("CROSS JOIN (SELECT 1 AS integer_value) caller_columns")
                        .where("integer_value = 1")
                        .where(id: [first.id, second.id])
                        .order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
      expect(relation.count).to eq(2)
    end

    it "preserves a caller join using the internal alias unquoted" do
      relation = Contact.joins("CROSS JOIN (SELECT 1 AS marker) typed_eav_sort_values")
                        .where(id: [first.id, second.id])
                        .order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
    end

    it "preserves a caller FROM subquery" do
      relation = Contact.from("(SELECT * FROM contacts) contacts")
                        .where(id: [first.id, second.id])
                        .order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
      expect(relation.to_sql).not_to include("LEFT OUTER JOIN")
    end

    it "supports a host table named like the internal join alias" do
      Contact.connection.execute("CREATE TEMPORARY VIEW typed_eav_sort_values AS SELECT * FROM contacts")
      stub_const("ReservedSortContact", Class.new(Contact) do
        self.table_name = "typed_eav_sort_values"
        self.primary_key = "id"
        self.inheritance_column = :_type_disabled
      end)
      relation = ReservedSortContact.where(id: [first.id, second.id]).order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
      expect(relation.to_sql).not_to include("LEFT OUTER JOIN")
    end

    it "preserves grouped host results" do
      relation = Contact.where(id: [first.id, second.id])
                        .select("contacts.id")
                        .group("contacts.id")
                        .order_typed_eav("score", scope: nil)

      expect(relation.map(&:id)).to eq([second.id, first.id])
      expect(relation.map(&:id).uniq).to eq(relation.map(&:id))
    end

    it "preserves grouping added after typed ordering" do
      relation = Contact.where(id: [first.id, second.id])
                        .order_typed_eav("score", scope: nil)
                        .group("contacts.id")

      expect(relation.map(&:id)).to eq([second.id, first.id])
    end

    it "preserves distinct host results" do
      relation = Contact.where(id: [first.id, second.id])
                        .select("contacts.id")
                        .distinct
                        .order_typed_eav("score", scope: nil)

      # PostgreSQL requires an ORDER BY expression to appear in a DISTINCT
      # projection. Keep this regression at relation composition level so it
      # does not certify an invalid execution shape for callers that selected
      # only the host primary key.
      expect(relation.distinct_value).to be(true)
      expect(relation.to_sql).to include("SELECT DISTINCT")
    end
  end
end
