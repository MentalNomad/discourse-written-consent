# frozen_string_literal: true

require "date"
require "digest"
require "json"

module DiscourseExcomPolls
  # Calendar policy, not a legal conclusion about a particular notice.
  # Timezone conversion is injected so this can run without Rails.
  class BusinessCalendar
    attr_reader :id

    def initialize(zone_id:, to_local:, from_local:, extra_holidays: [], end_of_day: false)
      @to_local, @from_local = to_local, from_local
      @extra = extra_holidays.map { |d| Date.iso8601(d) }.uniq.sort
      @end_of_day = end_of_day
      @holiday_cache = {}
      @id = Digest::SHA256.hexdigest(JSON.generate(["va-holidays-v1", zone_id, @extra.map(&:iso8601), end_of_day]))
    end

    def self.for_rails(zone_id: "America/New_York", **options)
      zone = ActiveSupport::TimeZone[zone_id]
      raise ArgumentError, "Unknown timezone" unless zone
      new(zone_id: zone_id, to_local: ->(at) { Time.at(at).in_time_zone(zone) },
          from_local: ->(*parts) { zone.local(*parts).to_i }, **options)
    end

    def initial_close_at(opened_at)
      local = @to_local.call(opened_at)
      target = Date.new(local.year, local.month, local.day) >> 2
      @from_local.call(target.year, target.month, target.day, local.hour, local.min, local.sec)
    end

    def close_after_notice(notice_at, days: 10)
      raise ArgumentError, "Notice period must be at least ten business days" unless days.is_a?(Integer) && days >= 10
      local = @to_local.call(notice_at)
      date = Date.new(local.year, local.month, local.day)
      remaining = days
      while remaining.positive?
        date += 1
        remaining -= 1 if business_day?(date)
      end
      if @end_of_day
        date += 1
        @from_local.call(date.year, date.month, date.day, 0, 0, 0)
      else
        @from_local.call(date.year, date.month, date.day, local.hour, local.min, local.sec)
      end
    end

    def business_day?(date)
      !date.saturday? && !date.sunday? && !@extra.include?(date) && !holidays(date.year).include?(date)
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
