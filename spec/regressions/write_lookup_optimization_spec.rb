# frozen_string_literal: true

require "spec_helper"

# Round-1 write-path characterization. A sparse write should hydrate only the
# winning definition named by the caller, and a nested update should reuse the
# already-resolved definition when it updates an existing Value.
RSpec.describe "write lookup optimization", type: :model do
  def field_selects(&block)
    queries = []
    callback = lambda do |_, _, _, _, payload|
      sql = payload[:sql]
      queries << sql if payload[:name] != "SCHEMA" && sql.match?(/SELECT.*FROM\s+"typed_eav_fields"/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    queries
  end

  def field_instantiations(&block)
    events = []
    callback = lambda do |_, _, _, _, payload|
      events << payload if payload[:class_name].to_s.start_with?("TypedEAV::Field::")
    end
    ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record", &block)
    events.sum { |payload| payload[:record_count] }
  end

  describe "single-name setter lookup" do
    let!(:target_field) { create(:text_field, name: "target", entity_type: "Contact", scope: "tenant_1") }
    let(:other_fields) do
      19.times.map do |index|
        create(:text_field, name: "other_#{index}", entity_type: "Contact", scope: "tenant_1")
      end
    end
    let(:contact) { create(:contact, tenant_id: "tenant_1") }

    before { other_fields }

    it "hydrates only the requested definition" do
      queries = nil
      instantiated = field_instantiations do
        queries = field_selects do
          contact.set_typed_eav_value("target", "value")
        end
      end

      expect(queries.size).to eq(1)
      expect(queries.first).to match(/"name"\s*=/i)
      expect(instantiated).to eq(1)
      expect(contact.typed_values.first.field_id).to eq(target_field.id)
    end

    it "observes a renamed definition instead of retaining a write lookup" do
      contact.set_typed_eav_value("target", "before")
      contact.save!

      target_field.update!(name: "renamed")

      expect(contact.set_typed_eav_value("target", "stale")).to be_nil
      expect(contact.set_typed_eav_value("renamed", "after")).to be_present
      expect(contact.typed_values.first.field_id).to eq(target_field.id)
      expect(contact.typed_values.first.value).to eq("after")
    end

    it "reuses the resolved field when updating an existing value" do
      contact.set_typed_eav_value("target", "before")
      contact.save!
      reloaded = contact.reload

      queries = field_selects do
        reloaded.set_typed_eav_value("target", "after")
      end

      expect(queries.size).to eq(1)
      expect(reloaded.typed_values.first.value).to eq("after")
    end
  end

  describe "partition winner changes" do
    let(:global_field) { create(:text_field, name: "status", entity_type: "Project") }
    let(:scope_field) { create(:text_field, name: "status", entity_type: "Project", scope: "tenant_1") }
    let!(:workspace_one_field) do
      create(:text_field, name: "status", entity_type: "Project", scope: "tenant_1", parent_scope: "workspace_1")
    end
    let!(:workspace_two_field) do
      create(:text_field, name: "status", entity_type: "Project", scope: "tenant_1", parent_scope: "workspace_2")
    end
    let(:project) { create(:project, tenant_id: "tenant_1", workspace_id: "workspace_1") }

    before { [global_field, scope_field] }

    it "keeps most-specific selection correct when the record changes partition" do
      project.set_typed_eav_value("status", "workspace one")
      expect(project.typed_values.first.field_id).to eq(workspace_one_field.id)

      project.workspace_id = "workspace_2"
      project.set_typed_eav_value("status", "workspace two")

      expect(project.typed_values.map(&:field_id)).to contain_exactly(workspace_one_field.id, workspace_two_field.id)
      value = project.typed_values.detect { |typed_value| typed_value.field_id == workspace_two_field.id }
      expect(value.value).to eq("workspace two")
    end
  end

  describe "nested updates of existing values" do
    let!(:age_field) { create(:integer_field, name: "age", entity_type: "Contact") }
    let!(:note_field) { create(:text_field, name: "note", entity_type: "Contact") }
    let(:contact) { create(:contact) }

    it "reuses resolved fields instead of lazy-loading each existing Value field" do
      TypedEAV::Value.create!(entity: contact, field: age_field, value: 21)
      TypedEAV::Value.create!(entity: contact, field: note_field, value: "old")
      reloaded = contact.reload

      queries = field_selects do
        reloaded.typed_eav_attributes = [
          { name: "age", value: 22 },
          { name: "note", value: "new" },
        ]
      end

      expect(queries.size).to eq(1)
      expect(reloaded.typed_values.map { |value| value.association(:field).loaded? }).to all(be(true))
      expect(reloaded.typed_eav_hash).to eq("age" => 22, "note" => "new")
    end

    it "does not replace a loaded dirty field association" do
      TypedEAV::Value.create!(entity: contact, field: age_field, value: 21)
      alternate = create(:integer_field, name: "alternate", entity_type: "Contact")
      reloaded = contact.reload
      existing = reloaded.typed_values.load.first
      existing.association(:field).target = alternate

      reloaded.typed_eav_attributes = [{ name: "age", value: 22 }]

      expect(existing.association(:field).target).to equal(alternate)
      expect(existing.value).to eq(22)
    end
  end
end
