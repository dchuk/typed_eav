# frozen_string_literal: true

require "spec_helper"

# Scalar queries should resolve only the requested field definition on the
# successful path while retaining partition precedence. Unknown names still
# load the visible set so the public diagnostic lists every available field.
RSpec.describe "scalar definition lookup", type: :model do
  def field_selects(&block)
    queries = []
    callback = lambda do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"

      queries << payload[:sql] if payload[:sql].match?(/SELECT.*FROM\s+"typed_eav_fields"/i)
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

  let!(:global_score) { create(:integer_field, name: "score", entity_type: "Contact") }
  let!(:scoped_score) { create(:integer_field, name: "score", entity_type: "Contact", scope: "tenant_1") }
  let!(:unused_fields) do
    5.times.map do |index|
      create(:text_field, name: "unused_#{index}", entity_type: "Contact", scope: "tenant_1")
    end
  end

  before { unused_fields }

  it "loads only the requested definitions while retaining partition precedence" do
    scoped_host = create(:contact, name: "Scoped value", tenant_id: "tenant_1")
    global_host = create(:contact, name: "Global value", tenant_id: "tenant_1")
    TypedEAV::Value.create!(entity: scoped_host, field: scoped_score, value: 10)
    TypedEAV::Value.create!(entity: global_host, field: global_score, value: 20)

    queries = nil
    instantiated = field_instantiations do
      queries = field_selects do
        expect(
          Contact.where(id: [scoped_host.id, global_host.id])
                 .order_typed_eav("score", scope: "tenant_1")
                 .to_a,
        ).to eq([scoped_host, global_host])
      end
    end

    expect(queries).to have_attributes(size: 1)
    expect(instantiated).to eq(2)
  end

  it "loads all visible definitions only when reporting an unknown name" do
    error = nil
    queries = nil
    instantiated = field_instantiations do
      queries = field_selects do
        Contact.order_typed_eav("missing", scope: "tenant_1")
      rescue ArgumentError => e
        error = e
      end
    end

    expect(error.message).to include("Available fields:")
    %w[score unused_0 unused_1 unused_2 unused_3 unused_4].each do |name|
      expect(error.message).to include(name)
    end
    expect(queries).to have_attributes(size: 2)
    expect(instantiated).to eq(7)
  end
end
