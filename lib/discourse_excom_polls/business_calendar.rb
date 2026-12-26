# frozen_string_literal: true

require "date"
require "digest"
require "json"

module DiscourseExcomPolls
  # Calendar rules for synthetic motions.
  # Timezone conversion is injected so this can run without Rails.
  class BusinessCalendar
    MONTHS = (1..36)
    NOTICE_DAYS = (1..365)
    PRESETS = { "weekdays" => "weekdays-v1", "virginia" => "va-holidays-v1" }.freeze
    attr_reader :id, :legacy_same_time_id, :zone_id

    def initialize(zone_id:, to_local:, from_local:, holiday_calendar: "weekdays", extra_holidays: [])
      raise ArgumentError, "Unknown calendar" unless PRESETS.key?(holiday_calendar)
      @zone_id, @preset = zone_id, holiday_calendar
      @to_local, @from_local = to_local, from_local
      @extra = extra_holidays.map do |d|
        raise ArgumentError, "Expected YYYY-MM-DD" unless d.is_a?(String) && d.match?(/\A\d{4}-\d\d-\d\d\z/)
        Date.iso8601(d)
      end.uniq.sort
      @holiday_cache = {}
      basis = [PRESETS.fetch(@preset), zone_id, @extra.map(&:iso8601)]
      @id = Digest::SHA256.hexdigest(JSON.generate(basis + [true]))
      @legacy_same_time_id = Digest::SHA256.hexdigest(JSON.generate(basis + [false]))
    end

    def snapshot
      { "zone_id" => zone_id, "holiday_calendar" => @preset, "extra_holidays" => @extra.map(&:iso8601) }
    end

    def self.for_motion(state)
      # The original exercise used this fixed calendar. The workflow also
      # checks its stored ID, so a mismatched calendar cannot shift a cutoff.
      saved = state.fetch("calendar") do
        { "zone_id" => "America/New_York", "holiday_calendar" => "virginia", "extra_holidays" => [] }
      end
      for_rails(zone_id: saved.fetch("zone_id"), holiday_calendar: saved.fetch("holiday_calendar"),
                extra_holidays: saved.fetch("extra_holidays"))
    end

    def self.for_rails(zone_id: "UTC", **options)
      zone = ActiveSupport::TimeZone[zone_id]
      unless zone && (zone_id == "UTC" || zone.tzinfo.identifier == zone_id)
        raise ArgumentError, "Expected an IANA time zone"
      end
      new(zone_id: zone_id, to_local: ->(at) { Time.at(at).in_time_zone(zone) },
          from_local: ->(*parts) { zone.local(*parts).to_i }, **options)
    end

    def initial_close_at(opened_at, months: 2)
      raise ArgumentError, "Invalid voting period" unless months.is_a?(Integer) && MONTHS.cover?(months)
      local = @to_local.call(opened_at)
      target = Date.new(local.year, local.month, local.day) >> months
      @from_local.call(target.year, target.month, target.day, local.hour, local.min, local.sec)
    end

    def close_after_notice(notice_at, days: 10)
      raise ArgumentError, "Invalid notice period" unless days.is_a?(Integer) && NOTICE_DAYS.cover?(days)
      local = @to_local.call(notice_at)
      date = Date.new(local.year, local.month, local.day)
      remaining = days
      while remaining.positive?
        date += 1
        remaining -= 1 if business_day?(date)
      end
      # The entire last day counts. Increment the local date even if the
      # following day is a weekend, then convert midnight using that day's zone.
      date += 1
      @from_local.call(date.year, date.month, date.day, 0, 0, 0)
    end

    def deadline_text(deadline)
      midnight = @to_local.call(deadline)
      # A retried announcement from a legacy test may have a non-midnight cutoff.
      unless midnight.hour.zero? && midnight.min.zero? && midnight.sec.zero?
        return "before #{midnight.strftime('%B %-d, %Y at %H:%M:%S')} #{zone_id}"
      end
      final_date = @to_local.call(deadline - 1)
      "through #{final_date.strftime('%B %-d, %Y')} (before midnight #{zone_id} at the start of " \
        "#{midnight.strftime('%B %-d, %Y')})"
    end

    def business_day?(date)
      return false if date.saturday? || date.sunday? || @extra.include?(date)
      @preset == "weekdays" || !holidays(date.year).include?(date)
    end

    private

    def nth_weekday(year, month, weekday, number)
      first = Date.new(year, month, 1)
      first + ((weekday - first.wday) % 7) + 7 * (number - 1)
    end

    def holidays(year)
      @holiday_cache[year] ||= begin
        fixed = ((year - 1)..(year + 1)).flat_map do |y|
          [[1, 1], [6, 19], [7, 4], [11, 11], [12, 25]].flat_map do |month, day|
            date = Date.new(y, month, day)
            [date, date.saturday? ? date - 1 : date.sunday? ? date + 1 : date]
          end
        end
        may_last = Date.new(year, 5, -1)
        thanksgiving = nth_weekday(year, 11, 4, 4)
        (fixed + [nth_weekday(year, 1, 1, 3), nth_weekday(year, 2, 1, 3),
                  may_last - ((may_last.wday - 1) % 7), nth_weekday(year, 9, 1, 1),
                  nth_weekday(year, 10, 1, 2), nth_weekday(year, 11, 1, 1) + 1,
                  thanksgiving, thanksgiving + 1]).uniq
      end
    end
  end
end
