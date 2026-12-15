import { RevenueMetricValue } from '../../api'

type FunnelStep = {
  name: string
  visitors: number
  dropoff: number
  conversion_rate: number
  conversion_rate_step: number
  revenue?: RevenueMetricValue
  revenue_per_visitor?: RevenueMetricValue
}

type FunnelResults = {
  all_visitors: number
  steps: FunnelStep[]
}

export enum FunnelType {
  sequential = 'sequential',
  flexible = 'flexible',
  strict = 'strict'
}

export type FunnelResponse = {
  results: FunnelResults
  comparison_results?: FunnelResults
  query: {
    funnel: { type: FunnelType }
    date_range: [string, string]
    comparison_date_range?: [string, string]
  }
}

export type StepOutcome = {
  visitors: number
  rate: number
}

export type StepValues = {
  visitors: number
  conversionRate: number
  continued: StepOutcome
  droppedOff: StepOutcome
  revenue: RevenueMetricValue | null
  revenuePerVisitor: RevenueMetricValue | null
}

export type StepMetrics = StepValues & {
  label: string
  comparison: StepValues | null
}

function stepValues(step: FunnelStep): StepValues {
  const droppedOffRate =
    step.dropoff === 0 ? 0 : 100 - step.conversion_rate_step

  return {
    visitors: step.visitors,
    conversionRate: step.conversion_rate,
    revenue: step.revenue ?? null,
    revenuePerVisitor: step.revenue_per_visitor ?? null,
    continued: { visitors: step.visitors, rate: step.conversion_rate_step },
    droppedOff: { visitors: step.dropoff, rate: droppedOffRate }
  }
}

export function conversionRateChange(
  current: number,
  previous: number
): number {
  return Math.round((current - previous) * 10) / 10
}

export function stepMetrics(funnel: FunnelResponse): StepMetrics[] {
  const previous = funnel.comparison_results

  return funnel.results.steps.map((step, index) => ({
    label: step.name,
    ...stepValues(step),
    comparison: previous ? stepValues(previous.steps[index]) : null
  }))
}
