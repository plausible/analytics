import {
  expectPlausibleInAction,
  isPageviewEvent,
  isEngagementEvent,
  switchByMode
} from './support/test-utils'
import { expect, test } from '@playwright/test'
import { LOCAL_SERVER_ADDR } from './support/server'
import { initializePageDynamically } from './support/initialize-page-dynamically'
import { ScriptConfig } from './support/types'
import {
  mockManyRequests,
  resolveWithTimestamps
} from './support/mock-many-requests'

const DEFAULT_CONFIG: ScriptConfig = {
  domain: 'example.com',
  endpoint: `${LOCAL_SERVER_ADDR}/api/event`,
  captureOnLocalhost: true
}

test.beforeEach(async ({ page }) => {
  await page
    .context()
    .route(new RegExp('(http|https)://example\\.com.*'), async (route) => {
      await route.fulfill({
        status: 200,
        contentType: 'text/html',
        body: /* HTML */ `<!DOCTYPE html>
          <html>
            <head>
              <title>mocked page</title>
            </head>
            <body>
              mocked page
            </body>
          </html>`
      })
    })
})

for (const mode of ['web', 'esm']) {
  test(`tagged events tracking is always on (${mode})`, async ({ page }, {
    testId
  }) => {
    const config = { ...DEFAULT_CONFIG }
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig: switchByMode(
        {
          web: config,
          esm: `<script type="module">import { init, track } from '/tracker/js/npm_package/plausible.js'; init(${JSON.stringify(
            config
          )})</script>`
        },
        mode
      ),
      bodyContent: /* HTML */ `<a
        class="plausible-event-name=Purchase plausible-event-discounted=true plausible-revenue-currency=EUR plausible-revenue-amount=13.32"
        href="https://example.com/target"
        >Purchase</a
      >`
    })
    await expectPlausibleInAction(page, {
      action: async () => {
        await page.goto(url)
        await page.click('a')
      },
      expectedRequests: [
        {
          n: 'Purchase',
          p: { discounted: 'true', url: 'https://example.com/target' },
          $: { currency: 'EUR', amount: '13.32' }
        }
      ],
      shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
    })
    await expect(page.getByText('mocked page')).toBeVisible()
  })
}

for (const mode of ['legacy', 'web']) {
  test.describe(`tagged events feature legacy/v2 parity (${mode})`, () => {
    test('tracks link click and child of link click when link is tagged (using plausible-event-... double dash syntax)', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ ` <a
          class="plausible-event-name--Payment+Complete should ignore-this plausible-event-amount--100 plausible-event-method--Credit+Card"
          href="https://example.com/payment?secret=foo"
        >
          <h1>✅</h1>
        </a>`
      })
      await page.goto(url)

      const expectedRequests = [
        {
          n: 'Payment Complete',
          p: {
            amount: '100',
            method: 'Credit Card',
            url: 'https://example.com/payment?secret=foo'
          }
        }
      ]
      await expectPlausibleInAction(page, {
        action: () => page.click('a', { modifiers: ['ControlOrMeta'] }), // open in new tab
        expectedRequests,
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })

      await expectPlausibleInAction(page, {
        action: () => page.click('h1'),
        expectedRequests,
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks link press when its parent div is tagged (using plausible-event-... equals syntax)', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<div
          class="plausible-event-name=Reset+Password plausible-event-foo=bar"
        >
          <a href="https://example.com/reset?verification=123"
            >Reset password</a
          >
        </div>`
      })
      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.press('a', 'Enter'),
        expectedRequests: [
          {
            n: 'Reset Password',
            p: {
              foo: 'bar',
              url: 'https://example.com/reset?verification=123'
            }
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks tagged form submitted using Enter in text input', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ ` <form
          class="plausible-event-name=Signup plausible-event-type=Newsletter"
          action="https://example.com/register"
          method="post"
        >
          <h2>Newsletter Signup</h2>
          <label for="email">Email:</label>
          <input type="email" />
          <input type="submit" value="Submit" />
        </form>`
      })
      await page.goto(url)

      // if the form is tagged, clicks within the form should not trigger events
      await expectPlausibleInAction(page, {
        action: async () => {
          await page.click('form')
          await page.click('h2')
          await page.click('label', { button: 'right' })
        },
        expectedRequests: [],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })

      await expectPlausibleInAction(page, {
        action: async () => {
          await page.fill('input[type="email"]', 'anything@example.com')
          await page.press('input[type="email"]', 'Enter')
        },
        expectedRequests: [
          {
            n: 'Signup',
            p: { type: 'Newsletter' }
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks only submit in a form when its parent is tagged', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ ` <div class="plausible-event-name=Form+Submit">
          <form action="https://example.com/register" method="post">
            <input type="text" />
            <input type="submit" value="Submit" />
          </form>
        </div>`
      })
      await page.goto(url)

      // if the form parent is tagged, clicks within the form should not trigger events
      await expectPlausibleInAction(page, {
        action: async () => {
          await page.click('form')
          await page.click('input[type="text"]')
        },
        expectedRequests: [],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })

      await expectPlausibleInAction(page, {
        action: () => page.click('input[type="submit"]'),
        expectedRequests: [
          {
            n: 'Form Submit'
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks tagged span click and clicks on any child', async ({ page }, {
      testId
    }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<span
          class="plausible-event-name=Custom+Event plausible-event-foo=bar"
          ><strong>any</strong>text</span
        >`
      })
      await page.goto(url)

      const expectedRequests = [
        {
          n: 'Custom Event',
          p: { foo: 'bar' }
        }
      ]

      await expectPlausibleInAction(page, {
        action: () => page.click('span'),
        expectedRequests,
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })

      await expectPlausibleInAction(page, {
        action: () => page.click('strong'),
        expectedRequests,
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks tagged button click', async ({ page }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<button
          class="plausible-event-name=Custom+Event plausible-event-foo=bar"
        >
          ✅
        </button>`
      })
      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.click('button'),
        expectedRequests: [
          {
            n: 'Custom Event',
            p: { foo: 'bar' }
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks dynamically added tagged button', async ({ page }, {
      testId
    }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: ''
      })
      await page.goto(url)

      await page.evaluate(() => {
        return new Promise((resolve) => {
          let taggedElement
          while (!taggedElement) {
            if (window.plausible?.l !== true) {
              continue
            } else {
              taggedElement = document.createElement('button')
              taggedElement.classList.add('plausible-event-name=Custom+Event')
              taggedElement.innerHTML += 'Dynamic'
              document.body.appendChild(taggedElement)
            }
          }
          resolve(true)
        })
      })

      await expectPlausibleInAction(page, {
        action: () => page.click('button'),
        expectedRequests: [
          {
            n: 'Custom Event'
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('tracks tagged links without delaying navigation, relying on fetch options.keepalive to deliver tracking events', async ({
      page
    }, { testId }) => {
      const eventsApiMock = await mockManyRequests({
        page,
        path: '**/api/event',
        awaitedRequestCount: 1,
        responseDelay: 500
      })
      const targetPage = await initializePageDynamically(page, {
        testId,
        scriptConfig: '',
        bodyContent: /* HTML */ `<h1>Subscription successful</h1>`,
        path: '/target'
      })
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG, autoCapturePageviews: false },
            legacy:
              '<script async src="/tracker/js/plausible.local.manual.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<a
          class="plausible-event-name=Subscribe"
          href="${targetPage.url}"
          >Click to subscribe</a
        >`
      })
      await page.goto(url)
      const navigationPromise = page.waitForRequest(targetPage.url, {
        timeout: 2000
      })
      await page.click('a')
      const [[trackingRequestList, trackingResponseTime], [, navigationTime]] =
        await resolveWithTimestamps([
          eventsApiMock.getRequestList(),
          navigationPromise
        ])
      await expect(page.getByText('Subscription successful')).toBeVisible()
      expect(navigationTime).toBeLessThanOrEqual(trackingResponseTime)
      expect(trackingRequestList).toEqual([
        expect.objectContaining({
          n: 'Subscribe',
          p: {
            url: `${LOCAL_SERVER_ADDR}${targetPage.url}`
          }
        })
      ])
    })

    test('tracks tagged link clicks even if the link is within an svg tag, but fails to include href properly', async ({
      page
    }, { testId }) => {
      const targetPage = await initializePageDynamically(page, {
        testId,
        scriptConfig: '',
        bodyContent: /* HTML */ `<h1>Navigation successful</h1>`,
        path: '/target'
      })
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `
          <svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg">
            <a class="plausible-event-name=link+click" href="${targetPage.url}">
              <circle cx="50" cy="50" r="50" />
            </a>
          </svg>
        `
      })

      const pageErrors: Error[] = []
      page.on('pageerror', (err) => pageErrors.push(err))

      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.click('circle'),
        expectedRequests: [
          {
            n: 'link click',
            p: {
              expected: { url: {} },
              __expectation__: (actual) =>
                actual && JSON.stringify(actual) === '{"url":{}}'
            }
          }
        ],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })

      expect(pageErrors).toHaveLength(0)
      await expect(page.getByText('Navigation successful')).toBeVisible()
    })

    test('does not track button without plausible-event-name class', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<button class="anything">✅</button>`
      })
      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.click('button'),
        refutedRequests: [{}],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })

    test('does not track click on span with class="plausible-event-name="', async ({
      page
    }, { testId }) => {
      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig: switchByMode(
          {
            web: { ...DEFAULT_CONFIG },
            legacy:
              '<script async src="/tracker/js/plausible.local.tagged-events.js"></script>'
          },
          mode
        ),
        bodyContent: /* HTML */ `<span class="plausible-event-name="
          >anything</span
        >`
      })
      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.click('span'),
        refutedRequests: [{}],
        shouldIgnoreRequest: [isPageviewEvent, isEngagementEvent]
      })
    })
  })
}

test.describe('tagged events feature when using legacy .compat extension', () => {
  for (const { caseName, linkAttributes, click, expected, skip } of [
    {
      caseName: 'navigates when left clicking on tagged link',
      linkAttributes: '',
      click: { element: 'a' },
      expected: { requestsOnSamePage: 1, requestsOnOtherPages: 0 }
    },
    {
      caseName:
        'navigates when left clicking on tagged link with Ctrl or Meta key',
      linkAttributes: '',
      click: { element: 'a', modifiers: ['ControlOrMeta' as const] },
      expected: { requestsOnSamePage: 0, requestsOnOtherPages: 1 },
      skip: (browserName) =>
        test.skip(
          browserName === 'webkit',
          'does not open links with such clicks (works when testing manually in macOS Safari)'
        )
    },
    {
      caseName:
        'navigates when left clicking on child element of target="_blank" tagged link',
      linkAttributes: 'target="_blank"',
      click: { element: 'a[target="_blank"] > h1' },
      expected: { requestsOnSamePage: 0, requestsOnOtherPages: 1 }
    },
    {
      caseName:
        'does not navigate when left clicking on tagged link that has called event.preventDefault()',
      linkAttributes: 'onclick="event.preventDefault()"',
      click: { element: 'a' },
      expected: { requestsOnSamePage: 0, requestsOnOtherPages: 0 }
    }
  ]) {
    test(`tracks and ${caseName}`, async ({ page, browserName }, {
      testId
    }) => {
      if (skip) {
        skip(browserName)
      }
      const outboundUrl = 'https://other.example.com/target'
      const outboundMockOptions = {
        page,
        path: outboundUrl,
        fulfill: {
          status: 200,
          contentType: 'text/html',
          body: /* HTML */ `<!DOCTYPE html>
            <html>
              <head>
                <title>other page</title>
              </head>
              <body>
                other page
              </body>
            </html>`
        },
        awaitedRequestCount: 2,
        mockRequestTimeout: 2000
      }

      const outboundMockForOtherPages = await mockManyRequests({
        ...outboundMockOptions,
        scopeMockToPage: false
      })
      const outboundMockForSamePage = await mockManyRequests({
        ...outboundMockOptions,
        scopeMockToPage: true
      })

      const { url } = await initializePageDynamically(page, {
        testId,
        scriptConfig:
          '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>',
        bodyContent: /* HTML */ `<a
          class="plausible-event-name=outbound"
          ${linkAttributes}
          href="${outboundUrl}"
          ><h1>➡️</h1></a
        >`
      })
      await page.goto(url)

      await expectPlausibleInAction(page, {
        action: () => page.click(click.element, { modifiers: click.modifiers }),
        expectedRequests: [{ n: 'outbound', p: { url: outboundUrl } }]
      })

      const [requestsOnOtherPages, requestsOnSamePage] = await Promise.all([
        outboundMockForOtherPages.getRequestList().then((d) => d.length),
        outboundMockForSamePage.getRequestList().then((d) => d.length)
      ])
      expect({ requestsOnOtherPages, requestsOnSamePage }).toEqual(expected)
    })
  }

  test('tracking delays navigation until the tracking request has finished', async ({
    page
  }, { testId }) => {
    const eventsApiMock = await mockManyRequests({
      page,
      path: '**/api/event',
      awaitedRequestCount: 1,
      responseDelay: 1000
    })
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Subscription successful</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig:
        '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>',
      bodyContent: /* HTML */ `<a
        class="plausible-event-name=Subscribe"
        href="${targetPage.url}"
        >Click to subscribe</a
      >`
    })
    await page.goto(url)
    const navigationPromise = page.waitForRequest(targetPage.url, {
      timeout: 2000
    })
    const trackingPromise = page.waitForResponse('**/api/event', {
      timeout: 2000
    })
    await page.click('a')
    const [[, trackingResponseTime], [, navigationTime]] =
      await resolveWithTimestamps([trackingPromise, navigationPromise])
    await expect(page.getByText('Subscription successful')).toBeVisible()
    expect(trackingResponseTime).toBeLessThanOrEqual(navigationTime)
    await expect(eventsApiMock.getRequestList()).resolves.toEqual([
      expect.objectContaining({
        n: 'Subscribe',
        p: {
          url: `${LOCAL_SERVER_ADDR}${targetPage.url}`
        }
      })
    ])
  })

  test('if the tracking requests delays navigation for more than 5s, it navigates anyway, without waiting for the request to resolve', async ({
    page
  }, { testId }) => {
    test.setTimeout(20000)
    await mockManyRequests({
      page,
      path: '**/api/event',
      awaitedRequestCount: 1,
      responseDelay: 6000
    })
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Subscription successful</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig:
        '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>',
      bodyContent: /* HTML */ `<a
        class="plausible-event-name=Subscribe"
        href="${targetPage.url}"
        >Click to subscribe</a
      >`
    })
    await page.goto(url)
    const navigationPromise = page.waitForRequest(targetPage.url, {
      timeout: 6000
    })
    await page.click('a')
    await navigationPromise
    await expect(page.getByText('Subscription successful')).toBeVisible()
  })

  test('does not track link without plausible-event-name class, the link still navigates as it should', async ({
    page
  }, { testId }) => {
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Subscription successful</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig:
        '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>',
      bodyContent: /* HTML */ `<a
        class="plausible-event-key=value"
        href="${targetPage.url}"
        >Click to subscribe</a
      >`
    })
    await page.goto(url)

    await expectPlausibleInAction(page, {
      action: () => page.click('a'),
      refutedRequests: [{}]
    })

    await expect(page.getByText('Subscription successful')).toBeVisible()
  })

  test('does not intercept navigation for links within svgs, causing slow track requests to fail', async ({
    page
  }, { testId }) => {
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Subscription successful</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig:
        '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>',
      bodyContent: /* HTML */ `
        <svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg">
          <a class="plausible-event-name=link+click" href="${targetPage.url}">
            <circle cx="50" cy="50" r="50" />
          </a>
        </svg>
      `
    })
    const pageErrors: Error[] = []
    page.on('pageerror', (err) => pageErrors.push(err))
    await page.goto(url)

    await expectPlausibleInAction(page, {
      action: () => page.click('a'),
      refutedRequests: [{}],
      responseDelay: 500,
      mockRequestTimeout: 250
    })
    expect(pageErrors).toHaveLength(0)

    await expect(page.getByText('Subscription successful')).toBeVisible()
  })
})

test.describe('tagged forms when using legacy .compat extension', () => {
  const compatScript =
    '<script id="plausible" async src="/tracker/js/plausible.compat.local.manual.tagged-events.js"></script>'

  test('submits a tagged form that has a control named "submit", keeping the clicked button value', async ({
    page
  }, { testId }) => {
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Form received</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig: compatScript,
      bodyContent: /* HTML */ `<form
        class="plausible-event-name=Signup"
        method="post"
        action="${targetPage.url}"
      >
        <input type="text" name="email" value="a@b.c" />
        <button type="submit" id="submit" name="submit" value="yes">Go</button>
      </form>`
    })
    await page.goto(url)
    const navigationPromise = page.waitForRequest(
      (request) => request.url().includes('/target'),
      { timeout: 6000 }
    )

    await expectPlausibleInAction(page, {
      action: () => page.click('button'),
      expectedRequests: [{ n: 'Signup' }]
    })

    const request = await navigationPromise
    expect(new URLSearchParams(request.postData() || '').get('submit')).toEqual(
      'yes'
    )
    await expect(page.getByText('Form received')).toBeVisible()
  })

  test('tracks a tagged form whose submit was prevented by the page, without submitting it', async ({
    page
  }, { testId }) => {
    const targetPage = await initializePageDynamically(page, {
      testId,
      scriptConfig: '',
      bodyContent: /* HTML */ `<h1>Form received</h1>`,
      path: '/target'
    })
    const { url } = await initializePageDynamically(page, {
      testId,
      scriptConfig: compatScript,
      bodyContent: /* HTML */ `<form
        class="plausible-event-name=Signup"
        method="get"
        action="${targetPage.url}"
        onsubmit="event.preventDefault()"
      >
        <button type="submit">Go</button>
      </form>`
    })
    await page.goto(url)
    const navigationPromise = page.waitForRequest(
      (request) => request.url().includes('/target'),
      { timeout: 2000 }
    )

    await expectPlausibleInAction(page, {
      action: () => page.click('button'),
      expectedRequests: [{ n: 'Signup' }]
    })

    await expect(navigationPromise).rejects.toThrow()
    await expect(page.getByText('Form received')).toHaveCount(0)
  })
})
