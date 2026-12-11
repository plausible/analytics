import { Interval } from '../stats/graph/intervals'
import { Role, UserContextValue } from '../user-context'
import {
  formatDayShort,
  formatTime,
  is12HourClock,
  parseUTCDate
} from '../util/date'

export enum AnnotationType {
  personal = 'personal',
  site = 'site'
}

/** This type signifies that the owner can't be shown. */
// type AnnotationOwnershipHidden = { owner_id: null; owner_name: null }

/** This type signifies that the original owner has been removed from the site. */
type AnnotationOwnershipDangling = { owner_id: null; owner_name: null }

type AnnotationOwnership =
  | AnnotationOwnershipDangling
  | { owner_id: number; owner_name: string }

export enum AnnotationGranularity {
  date = 'date',
  minute = 'minute'
}

// the DB side limit is 255, but this looks better in the UI
export const NOTE_MAX_LENGTH = 250

export type Annotation = {
  datetime: string
  granularity: AnnotationGranularity
  type: AnnotationType
  note: string

  id: number
  /** datetime in site timezone, example 2025-02-26T10:00:00 */
  inserted_at: string
  /** datetime in site timezone, example 2025-02-26T10:00:00 */
  updated_at: string
} & AnnotationOwnership

export type AnnotationPayload = Pick<
  Annotation,
  'note' | 'datetime' | 'granularity' | 'type'
>

export const ANNOTATION_TYPE_LABELS = {
  [AnnotationType.personal]: 'Personal note',
  [AnnotationType.site]: 'Site note'
}

export const getAnnotationAuthorship = (
  annotation: Pick<Annotation, 'type' | 'owner_name'>
): string => {
  if (annotation.type === AnnotationType.site && annotation.owner_name) {
    return annotation.owner_name
  }
  return ANNOTATION_TYPE_LABELS[annotation.type]
}

export const getAttributionDateLabel = (
  annotation: Pick<Annotation, 'datetime' | 'granularity'>
): string => {
  const date = parseUTCDate(annotation.datetime)
  const dayLabel = formatDayShort(date)
  if (annotation.granularity === AnnotationGranularity.minute) {
    const time = formatTime(date, {
      use12HourClock: is12HourClock(),
      includeMinutes: true
    })
    return `${dayLabel} ${time}`
  }
  return dayLabel
}

/** keep in sync with Plausible.Annotations */
const ROLES_WITH_MAYBE_SITE_ANNOTATIONS = [Role.admin, Role.editor, Role.owner]
const ROLES_WITH_PERSONAL_ANNOTATIONS = [
  Role.billing,
  Role.viewer,
  Role.admin,
  Role.editor,
  Role.owner
]

export function canEditAnnotation({
  type,
  user
}: {
  type: AnnotationType
  user: UserContextValue
}) {
  if (!user.loggedIn) {
    return false
  }
  switch (type) {
    case AnnotationType.site:
      // we don't check whether site annotations are available here:
      // even when site annotations aren't available,
      // the user should be able to downgrade them to personal, or delete them
      return ROLES_WITH_MAYBE_SITE_ANNOTATIONS.includes(user.role)
    case AnnotationType.personal:
      return ROLES_WITH_PERSONAL_ANNOTATIONS.includes(user.role)
    default:
      return false
  }
}

export function canShowAddAnnotationButton(props: {
  user: UserContextValue
  siteAnnotationsAvailable: boolean
}) {
  return (
    canAddAnnotation({ type: AnnotationType.personal, ...props }) ||
    canAddAnnotation({ type: AnnotationType.site, ...props })
  )
}

export function canAddAnnotation({
  type,
  user,
  siteAnnotationsAvailable
}: {
  type: AnnotationType
  user: UserContextValue
  siteAnnotationsAvailable: boolean
}) {
  switch (type) {
    case AnnotationType.site:
      return siteAnnotationsAvailable && canEditAnnotation({ type, user })
    case AnnotationType.personal:
      return canEditAnnotation({ type, user })
    default:
      return false
  }
}

/**
 * Floors the date to the closest start of week. The first week bucket of a
 * period that starts mid-week is labelled with the period start date instead of
 * the start of that week (see `Plausible.Stats.Time.date_or_weekstart/2`), so
 * dates of that partial week are grouped under `firstBucket` when it is given.
 */
const getWeekGroup = (dateString: string, firstBucket?: string | null) => {
  const startOfWeek = parseUTCDate(dateString)
    .startOf('week')
    .format('YYYY-MM-DD')
  if (firstBucket && startOfWeek < firstBucket && dateString >= firstBucket) {
    return firstBucket
  }
  return startOfWeek
}

/**
 * @param firstBucket - the first time label of the graph, needed to match
 * the partial first week of a period that starts mid-week
 */
export const getAnnotationDatetimeGroup = (
  annotation: Pick<Annotation, 'datetime' | 'granularity'>,
  interval: Interval,
  firstBucket?: string | null
): string => {
  const dateString = annotation.datetime.substring(0, 'YYYY-MM-DD'.length)
  switch (annotation.granularity) {
    case AnnotationGranularity.date: {
      switch (interval) {
        case Interval.month:
          // floors to closest start of month for the date
          return parseUTCDate(dateString).startOf('month').format('YYYY-MM-DD')
        case Interval.week:
          return getWeekGroup(dateString, firstBucket)
        case Interval.day:
        case Interval.hour:
        case Interval.minute:
          // floors to date
          return dateString
      }
      break
    }
    case AnnotationGranularity.minute: {
      switch (interval) {
        case Interval.month:
          // floors to closest start of month for the date
          return parseUTCDate(dateString).startOf('month').format('YYYY-MM-DD')
        case Interval.week:
          return getWeekGroup(dateString, firstBucket)
        case Interval.day:
          // floors to date
          return dateString
        case Interval.hour: {
          const [dateYYYYMMDD, timeHHMMSS] = annotation.datetime.split('T')
          // floors time to hour
          return `${dateYYYYMMDD}T${timeHHMMSS.substring(0, 'HH'.length)}:00:00`
        }
        case Interval.minute:
          return annotation.datetime
      }
    }
  }
}

export const groupAnnotationsByDatetime = <
  T extends Pick<Annotation, 'datetime' | 'granularity'>
>(
  annotations: T[],
  interval: Interval,
  firstBucket?: string | null
): Record<string, T[] | undefined> => {
  return annotations.reduce<Record<string, T[]>>((acc, annotation) => {
    const label = getAnnotationDatetimeGroup(annotation, interval, firstBucket)
    return { ...acc, [label]: [...(acc[label] ?? []), annotation] }
  }, {})
}

export const getAnnotationGranularity = (
  interval: Interval
): AnnotationGranularity => {
  switch (interval) {
    case Interval.minute:
    case Interval.hour:
      return AnnotationGranularity.minute
    case Interval.day:
    case Interval.week:
    case Interval.month:
      return AnnotationGranularity.date
  }
}

export const allAnnotationsAreFromThisExactDatetime = (
  annotations: Pick<Annotation, 'datetime'>[],
  datetime: string
): boolean => annotations.every((a) => a.datetime === datetime)

export const getApiFormattedPayload = ({
  granularity,
  datetime,
  ...payload
}: AnnotationPayload) => {
  switch (granularity) {
    case AnnotationGranularity.date:
      return { date: datetime, granularity, ...payload }
    case AnnotationGranularity.minute:
      return { datetime, granularity, ...payload }
  }
}
