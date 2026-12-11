import {
  FunnelResponse,
  FunnelType,
  conversionRateChange,
  stepMetrics
} from './metrics'

const results: FunnelResponse['results'] = {
  all_visitors: 250,
  steps: [
    {
      name: 'Visit /products',
      visitors: 100,
      dropoff: 150,
      conversion_rate: 100,
      conversion_rate_step: 40
    },
    {
      name: 'Add to cart',
      visitors: 60,
      dropoff: 40,
      conversion_rate: 60,
      conversion_rate_step: 60
    },
    {
      name: 'Purchase',
      visitors: 15,
      dropoff: 45,
      conversion_rate: 15,
      conversion_rate_step: 25,
      revenue: {
        short: '$1.2K',
        long: '$1,200.00',
        value: 1200,
        currency: 'USD'
      },
      revenue_per_visitor: {
        short: '$80.0',
        long: '$80.00',
        value: 80,
        currency: 'USD'
      }
    }
  ]
}

const comparison_results: NonNullable<FunnelResponse['comparison_results']> = {
  all_visitors: 200,
  steps: [
    {
      name: 'Visit /products',
      visitors: 80,
      dropoff: 120,
      conversion_rate: 100,
      conversion_rate_step: 40
    },
    {
      name: 'Add to cart',
      visitors: 40,
      dropoff: 40,
      conversion_rate: 50,
      conversion_rate_step: 50
    },
    {
      name: 'Purchase',
      visitors: 8,
      dropoff: 32,
      conversion_rate: 10,
      conversion_rate_step: 20,
      revenue: {
        short: '$800.0',
        long: '$800.00',
        value: 800,
        currency: 'USD'
      },
      revenue_per_visitor: {
        short: '$100.0',
        long: '$100.00',
        value: 100,
        currency: 'USD'
      }
    }
  ]
}

const funnel: FunnelResponse = {
  results,
  query: {
    funnel: { type: FunnelType.sequential },
    date_range: ['2021-01-02T00:00:00Z', '2021-01-02T23:59:59Z']
  }
}

describe('stepMetrics()', () => {
  it('gives one entry per step', () => {
    expect(stepMetrics(funnel).map(({ label }) => label)).toEqual([
      'Visit /products',
      'Add to cart',
      'Purchase'
    ])
  })

  it('takes continued visitors and step conversion rate from the response', () => {
    expect(stepMetrics(funnel).map(({ continued }) => continued)).toEqual([
      { visitors: 100, rate: 40 },
      { visitors: 60, rate: 60 },
      { visitors: 15, rate: 25 }
    ])
  })

  it('takes dropped-off visitors from the response and derives dropoff rates', () => {
    expect(stepMetrics(funnel).map(({ droppedOff }) => droppedOff)).toEqual([
      { visitors: 150, rate: 60 },
      { visitors: 40, rate: 40 },
      { visitors: 45, rate: 75 }
    ])
  })

  it('gives a zero dropped-off rate when no visitors reach the previous stage', () => {
    const emptyStep = {
      name: 'Visit /products',
      visitors: 0,
      dropoff: 0,
      conversion_rate: 0,
      conversion_rate_step: 0
    }

    const [firstStep] = stepMetrics({
      ...funnel,
      results: { all_visitors: 0, steps: [emptyStep] }
    })

    expect(firstStep.droppedOff).toEqual({ visitors: 0, rate: 0 })
  })

  it('keeps the visitors and the conversion rate of every step', () => {
    expect(
      stepMetrics(funnel).map(({ visitors, conversionRate }) => [
        visitors,
        conversionRate
      ])
    ).toEqual([
      [100, 100],
      [60, 60],
      [15, 15]
    ])
  })

  it('gives no entries for a funnel without steps', () => {
    expect(
      stepMetrics({ ...funnel, results: { ...results, steps: [] } })
    ).toEqual([])
  })

  it('leaves out the comparison when the funnel has none', () => {
    expect(stepMetrics(funnel).map(({ comparison }) => comparison)).toEqual([
      null,
      null,
      null
    ])
  })

  it('takes the comparison values from the matching comparison step', () => {
    const [firstStep, , thirdStep] = stepMetrics({
      ...funnel,
      comparison_results
    })

    expect(firstStep.comparison).toEqual({
      visitors: 80,
      conversionRate: 100,
      continued: { visitors: 80, rate: 40 },
      droppedOff: { visitors: 120, rate: 60 },
      revenue: null,
      revenuePerVisitor: null
    })
    expect(thirdStep.comparison).toEqual({
      visitors: 8,
      conversionRate: 10,
      continued: { visitors: 8, rate: 20 },
      droppedOff: { visitors: 32, rate: 80 },
      revenue: {
        short: '$800.0',
        long: '$800.00',
        value: 800,
        currency: 'USD'
      },
      revenuePerVisitor: {
        short: '$100.0',
        long: '$100.00',
        value: 100,
        currency: 'USD'
      }
    })
  })

  it('gives no revenue for the steps that are not revenue goals', () => {
    const [firstStep, secondStep] = stepMetrics(funnel)

    expect([firstStep, secondStep].map(({ revenue }) => revenue)).toEqual([
      null,
      null
    ])
  })

  it('keeps the revenue of a step whose goal is a revenue goal', () => {
    const [, , thirdStep] = stepMetrics(funnel)

    expect(thirdStep.revenue).toEqual({
      short: '$1.2K',
      long: '$1,200.00',
      value: 1200,
      currency: 'USD'
    })
    expect(thirdStep.revenuePerVisitor).toEqual({
      short: '$80.0',
      long: '$80.00',
      value: 80,
      currency: 'USD'
    })
  })

  it('keeps the current values next to the comparison values', () => {
    const [firstStep] = stepMetrics({ ...funnel, comparison_results })

    expect(firstStep.visitors).toBe(100)
    expect(firstStep.continued).toEqual({ visitors: 100, rate: 40 })
    expect(firstStep.comparison?.visitors).toBe(80)
    expect(firstStep.comparison?.continued).toEqual({ visitors: 80, rate: 40 })
  })
})

describe('conversionRateChange()', () => {
  it('gives the difference in percentage points', () => {
    expect(conversionRateChange(60.8, 52.7)).toBe(8.1)
  })

  it('is zero when the rates match', () => {
    expect(conversionRateChange(100, 100)).toBe(0)
  })

  it('is negative when the rate fell', () => {
    expect(conversionRateChange(10, 15)).toBe(-5)
  })
})
