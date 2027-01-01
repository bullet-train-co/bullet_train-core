class Webhooks::Outgoing::RedeliveryRange
  include ActiveModel::Model

  attr_reader :from, :to, :include_delivered

  validates :from, :to, presence: true
  validates :to, comparison: {greater_than: :from, message: :after_start}, if: -> { from && to }

  def initialize(time_zone:, from: nil, to: nil, include_delivered: nil)
    @from = parse_time(from, time_zone)
    @to = parse_time(to, time_zone)
    @include_delivered = ["1", true].include?(include_delivered)
  end

  private

  # Each picker submits its own offset. Interpret a local time without one in the form's default zone.
  def parse_time(value, time_zone)
    return unless value.is_a?(String)
    parts = Date._iso8601(value)
    return unless parts[:hour] && parts[:min] && Date.valid_date?(parts[:year], parts[:mon], parts[:mday])
    return if parts[:zone] && !parts[:offset]

    Time.find_zone!(time_zone).iso8601(value)
  rescue ArgumentError
    nil
  end
end
