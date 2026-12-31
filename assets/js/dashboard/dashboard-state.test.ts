import dayjs from 'dayjs'
import {
  dashboardStateDefaultValue,
  getDateForShiftedPeriod
} from './dashboard-state'
import { DashboardPeriod } from './dashboard-time-periods'
import { siteContextDefaultValue } from './site-context'
import { formatISO } from './util/date'

function shift(
  period: DashboardPeriod,
  date: string,
  direction: -1 | 1,
  statsBegin = '2026-11-15'
) {
  const result = getDateForShiftedPeriod({
    site: { ...siteContextDefaultValue, statsBegin },
    dashboardState: {
      ...dashboardStateDefaultValue,
      period,
      date: dayjs.utc(date)
    },
    direction
  })
  return result === null ? null : formatISO(result)
}

describe(`${getDateForShiftedPeriod.name}`, () => {
  beforeEach(() => {
    jest.useFakeTimers()
    jest.setSystemTime(new Date('2026-12-10T12:00:00Z'))
  })

  afterEach(() => {
    jest.useRealTimers()
  })

  describe('period=day', () => {
    it('shifts one day back and forward', () => {
      expect(shift(DashboardPeriod.day, '2026-12-01', -1)).toBe('2026-11-30')
      expect(shift(DashboardPeriod.day, '2026-12-01', 1)).toBe('2026-12-02')
    })

    it('does not shift before the day stats begin', () => {
      expect(shift(DashboardPeriod.day, '2026-11-16', -1)).toBe('2026-11-15')
      expect(shift(DashboardPeriod.day, '2026-11-15', -1)).toBeNull()
    })

    it('does not shift past today', () => {
      expect(shift(DashboardPeriod.day, '2026-12-09', 1)).toBe('2026-12-10')
      expect(shift(DashboardPeriod.day, '2026-12-10', 1)).toBeNull()
    })
  })

  describe('period=month', () => {
    it('shifts back into the month stats begin in', () => {
      expect(shift(DashboardPeriod.month, '2026-12-10', -1)).toBe('2026-11-10')
    })

    it('does not shift before the month stats begin in', () => {
      expect(shift(DashboardPeriod.month, '2026-11-10', -1)).toBeNull()
    })

    it('does not shift past the current month', () => {
      expect(shift(DashboardPeriod.month, '2026-11-30', 1)).toBe('2026-12-30')
      expect(shift(DashboardPeriod.month, '2026-12-10', 1)).toBeNull()
    })

    it('clamps to the last day of a shorter month', () => {
      expect(shift(DashboardPeriod.month, '2026-12-31', -1)).toBe('2026-11-30')
    })
  })

  describe('period=year', () => {
    const statsBegin = '2024-06-01'

    it('shifts one year back and forward', () => {
      expect(shift(DashboardPeriod.year, '2026-12-10', -1, statsBegin)).toBe(
        '2025-12-10'
      )
      expect(shift(DashboardPeriod.year, '2025-12-10', 1, statsBegin)).toBe(
        '2026-12-10'
      )
    })

    it('shifts back into the year stats begin in', () => {
      expect(shift(DashboardPeriod.year, '2025-03-01', -1, statsBegin)).toBe(
        '2024-03-01'
      )
    })

    it('does not shift before the year stats begin in', () => {
      expect(
        shift(DashboardPeriod.year, '2024-12-10', -1, statsBegin)
      ).toBeNull()
    })

    it('does not shift past the current year', () => {
      expect(
        shift(DashboardPeriod.year, '2026-01-10', 1, statsBegin)
      ).toBeNull()
    })
  })

  it('returns null for periods that cannot be shifted', () => {
    expect(shift(DashboardPeriod['28d'], '2026-12-01', -1)).toBeNull()
    expect(shift(DashboardPeriod.custom, '2026-12-01', -1)).toBeNull()
  })
})
