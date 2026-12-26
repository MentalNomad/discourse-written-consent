# frozen_string_literal: true

module DiscourseExcomPolls
  # Only the host chooses these options. After opening, the saved motion
  # supplies its electorate, threshold, deadline, calendar and display label.
  module SitePolicy
    module_function

    def for_opening(roster_size)
      expected = SiteSetting.discourse_excom_polls_board_size
      minimum = SiteSetting.discourse_excom_polls_minimum_approvals
      months = SiteSetting.discourse_excom_polls_voting_months
      days = SiteSetting.discourse_excom_polls_notice_business_days
      early = SiteSetting.discourse_excom_polls_early_object_option
      label = SiteSetting.discourse_excom_polls_organization_label
      raise Unavailable unless expected == roster_size && roster_size.positive?
      raise Unavailable unless minimum.is_a?(Integer) && minimum.between?(0, roster_size)
      raise Unavailable unless months.is_a?(Integer) && BusinessCalendar::MONTHS.cover?(months)
      raise Unavailable unless days.is_a?(Integer) && BusinessCalendar::NOTICE_DAYS.cover?(days)
      raise Unavailable unless [true, false].include?(early)
      raise Unavailable unless label.is_a?(String) && label.size <= 100 && !label.match?(/[[:cntrl:]\u2028\u2029]/)

      dates = SiteSetting.discourse_excom_polls_extra_holidays.to_s.strip
      calendar = BusinessCalendar.for_rails(
        zone_id: SiteSetting.discourse_excom_polls_time_zone.to_s.strip,
        holiday_calendar: SiteSetting.discourse_excom_polls_holiday_calendar,
        extra_holidays: dates.empty? ? [] : dates.split(",", -1).map(&:strip),
      )
      {
        calendar: calendar, voting_months: months, notice_business_days: days,
        minimum_approvals: minimum, early_object_option: early, organization_label: label.strip,
      }
    rescue ArgumentError
      raise Unavailable
    end
  end
end
