require "test_helper"

class Webhooks::Outgoing::IssuingModelTest < ActiveSupport::TestCase
  # A model that issues webhooks without Bullet Train's Records::Base, as in a standalone app.
  class Note < ActiveRecord::Base
    self.table_name = "issuing_model_test_notes"
    include Webhooks::Outgoing::IssuingModel
  end

  setup do
    ActiveRecord::Base.connection.create_table(:issuing_model_test_notes, force: true) do |t|
      t.string :body
      t.jsonb :webhook_data
    end
    Note.reset_column_information
  end

  test "a model without api_attributes must choose its payload instead of sending every column" do
    note = Note.create!(body: "internal")

    error = assert_raises(NotImplementedError) { note.outgoing_webhook_data(1) }
    assert_includes error.message, "#{Note.name} must define `outgoing_webhook_data(api_version)`"
  end

  test "a model with api_attributes, as every Bullet Train model has, sends its API representation" do
    note = Note.new(body: "hello")
    def note.api_attributes(api_version) = {"body" => body, "api_version" => api_version}

    assert_equal({"body" => "hello", "api_version" => 2}, note.outgoing_webhook_data(2))
  end

  test "the payload hook doesn't shadow a column named webhook_data" do
    note = Note.create!(webhook_data: {"kept" => true})
    assert_equal({"kept" => true}, note.reload.webhook_data)
  end
end
