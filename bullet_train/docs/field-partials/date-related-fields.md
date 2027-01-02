# Customizing `date_field` and `date_and_time_field` Field Partials

You can customize the format in which your `Date` and `DateTime` fields appear by passing the `format` option to your render calls. You can also use `date_format` and `time_format` to accomplish the same thing.

```erb
<%# For Date objects %>
<%= render 'shared/attributes/date', attribute: :date_test, format: "%m/%d" %>
<%= render 'shared/attributes/date', attribute: :date_test, date_format: "%m/%d" %>

<%# For DateTime objects %>
<%= render 'shared/attributes/date_and_time', attribute: :date_time_test, format: "%m/%d %I %p" %>
<%= render 'shared/attributes/date_and_time', attribute: :date_time_test, date_format: "%m/%d", time_format: "%I %p" %>
```

## Choosing time zones

The `date_and_time_field` picker starts in the user's time zone, falling back to the team's zone. Set `default_time_zone` to start in a specific zone and `alternative_time_zone` to offer a shortcut alongside the team and user zones. Each option takes a Rails time zone name.

```erb
<%= render 'shared/fields/date_and_time_field', method: :starts_at,
  other_options: {default_time_zone: current_team.time_zone, alternative_time_zone: 'UTC'} %>
```

With `alternative_time_zone` set, the picker offers **Other** even when the user and team share a time zone. Each field submits the selected time with its UTC offset.
