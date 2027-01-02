require "test_helper"
require "action_view/testing/resolvers"

class DateAndTimeFieldTest < ActionView::TestCase
  helper Account::DatesHelper, Account::TeamsHelper
  helper_method :current_user

  def current_user
    @user
  end

  setup do
    # The field wrapper is provided by the application's theme.
    controller.prepend_view_path(ActionView::FixtureResolver.new("shared/fields/_field.html.erb" => "<%= content_for(:field) %>"))
    @team = Struct.new(:time_zone).new("London")
    @user = Struct.new(:time_zone, :current_team).new("Tokyo", @team)
  end

  def render_field(**options)
    event = Struct.new(:starts_at).new(Time.utc(2026, 7, 1, 10))
    form = ActionView::Helpers::FormBuilder.new(:event, event, view, {})
    render "themes/tailwind_css/fields/date_and_time_field", form: form, method: :starts_at, other_options: options
  end

  test "a field without overrides still starts in the user's zone" do
    render_field
    assert_select "#event_starts_at[value='2026-07-01T19:00:00+09:00']"
    assert_select "a", text: "UTC", count: 0
  end

  test "a field can start in the team's zone and offer UTC" do
    render_field(default_time_zone: @team.time_zone, alternative_time_zone: "UTC")
    assert_select "#event_starts_at[value='2026-07-01T11:00:00+01:00']"
    assert_select "a[data-value='Etc/UTC']", text: "UTC"
  end

  test "an alternative is available even when the user and team have the same zone" do
    @user.time_zone = @team.time_zone
    render_field(alternative_time_zone: "Tokyo")
    assert_select "a[data-value='Asia/Tokyo']", text: "Tokyo"
    assert_select "a[data-value='Europe/London']", count: 1
  end
end
