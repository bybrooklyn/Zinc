# frozen_string_literal: true

module Fees
  CATEGORIES = {
    'adult'  => { label: 'membership adult',  cents: 12_125 },
    'junior' => { label: 'membership junior', cents: 6_015 },
    'senior' => { label: 'membership senior', cents: 9_075 }
  }.freeze

  LOCKER = 1_500
  STUDENT_PERCENT = 10

  def self.for(member)
    CATEGORIES.fetch(member.category)
  end

  # a share of an amount in cents, half a cent up
  def self.percent(cents, percent)
    (cents * percent + 50) / 100
  end
end
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
