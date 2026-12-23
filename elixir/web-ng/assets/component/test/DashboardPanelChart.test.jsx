import React from "react"
import {renderToStaticMarkup} from "react-dom/server"
import {afterEach, describe, expect, it, vi} from "vitest"

import * as DashboardPanelChart from "../src/DashboardPanelChart.jsx"
import {Component, dashboardPanelCategoryLabel} from "../src/DashboardPanelChart.jsx"

describe("DashboardPanelChart", () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it("formats axis labels in the saved zone and tooltip labels with a numeric offset", () => {
    expect(DashboardPanelChart.dashboardPanelTimeLabel).toBeTypeOf("function")

    const canonical = "2026-08-30T18:00:00Z"
    const axis = DashboardPanelChart.dashboardPanelTimeLabel(canonical, {
      timeZone: "America/Chicago",
      style: "axis",
      locale: "en-US",
    })
    const tooltip = DashboardPanelChart.dashboardPanelTimeLabel(canonical, {
      timeZone: "America/Chicago",
      style: "tooltip",
      locale: "en-US",
    })

    expect(axis).toContain("01:00 PM")
    expect(axis).not.toMatch(/GMT|UTC/u)
    expect(tooltip).toContain("01:00:00 PM")
    expect(tooltip).toMatch(/GMT-0?5(?::00)?/u)
  })

  it("preserves numeric categories while localizing datetime categories", () => {
    expect(
      dashboardPanelCategoryLabel("42", {
        fieldType: "number",
        timeZone: "America/Chicago",
        style: "axis",
      }),
    ).toBe("42")

    expect(
      dashboardPanelCategoryLabel("2026-08-30T18:00:00Z", {
        fieldType: "datetime",
        timeZone: "America/Chicago",
        style: "axis",
      }),
    ).toContain("01:00 PM")
  })

  it("renders forecast ETA using the saved zone with numeric-offset context", () => {
    const html = renderToStaticMarkup(
      <Component
        chart={{
          type: "forecast",
          unit: "%",
          rows: [
            {
              forecasted_at: "2026-06-12T12:00:00Z",
              exhaustion_at: "2026-08-01T12:00:00Z",
              label: "uplink-a",
              status: "ok",
              current: 63.5,
              current_text: "63.50",
              projected: 91.2,
              projected_text: "91.20",
              lower: null,
              upper: null,
              threshold: 80,
              threshold_text: "80",
            },
          ],
        }}
        timezone="America/Chicago"
      />,
    )

    expect(html).toContain("63.50%")
    expect(html).toContain("91.20%")
    expect(html).toContain("07:00:00 AM")
    expect(html).toMatch(/GMT-0?5(?::00)?/u)
    expect(html).toContain('dateTime="2026-08-01T12:00:00Z"')
    expect(html).toContain('data-user-time-zone="America/Chicago"')
    expect(html).toContain('data-user-time-style="tooltip"')
    expect(html).toMatch(
      /aria-label="Aug 01, 2026, 07:00:00 AM GMT-0?5(?::00)?; display zone America\/Chicago; canonical UTC 2026-08-01T12:00:00Z"/u,
    )
    expect(html).toContain('data-time-axis-start="2026-06-12T12:00:00Z"')
    expect(html).toContain('data-time-axis-end="2026-06-12T12:00:00Z"')
    expect(html).toContain('data-time-axis-zone="America/Chicago"')
    expect(html).toMatch(
      /aria-label="Time axis from Jun 12, 2026, 07:00:00 AM GMT-0?5(?::00)? to Jun 12, 2026, 07:00:00 AM GMT-0?5(?::00)?; display zone America\/Chicago; canonical UTC range 2026-06-12T12:00:00Z to 2026-06-12T12:00:00Z"/u,
    )
  })

  it("renders a gauge from its resolved texts", () => {
    const html = renderToStaticMarkup(
      <Component
        chart={{
          type: "gauge",
          percent: 20,
          text: "20.0",
          unit: "%",
          label: "Fleet",
          tone: "error",
          numerator_text: "3 available",
          denominator_text: "15 monitored",
          context: "3 of 15 devices available",
        }}
        trend={{direction: "down", percent_delta: -5, text: "4 -> 3 (-1)", label: "Compared to yesterday"}}
      />,
    )

    expect(html).toContain("20.0<span")
    expect(html).toContain("3 of 15 devices available")
    expect(html).toContain("3 available")
    expect(html).toContain("15 monitored")
    expect(html).toContain("Down -5.0%")
  })

  it("shows a gauge without a value as a dash and a real zero as zero", () => {
    const gauge = (percent, text) =>
      renderToStaticMarkup(
        <Component
          chart={{
            type: "gauge",
            percent,
            text,
            unit: "%",
            label: "Disk",
            tone: "primary",
            numerator_text: `${text} used`,
            denominator_text: "10 size",
            context: "Disk use",
          }}
        />,
      )

    const missing = gauge(null, "—")
    expect(missing).toContain("—")
    expect(missing).not.toContain(">%<")
    expect(missing).not.toContain("0.0")

    expect(gauge(0, "0.0")).toContain("0.0<span")
  })

  it("shows the trend text when a trend has no percentage, and 0.0% when it did not change", () => {
    const gauge = trend =>
      renderToStaticMarkup(
        <Component
          chart={{type: "gauge", percent: 50, text: "50.0", unit: "%", label: "Disk", tone: "primary"}}
          trend={{label: "Compared to yesterday", ...trend}}
        />,
      )

    const fromZero = gauge({direction: "up", percent_delta: null, text: "0.00 -> 5.00 (+5.00)"})
    expect(fromZero).toContain("0.00 -&gt; 5.00 (+5.00)")
    expect(fromZero).not.toContain("0.0%")

    expect(gauge({direction: "flat", percent_delta: null, text: null})).toContain("Flat —")
    expect(gauge({direction: "flat", percent_delta: 0, text: "5.00 -> 5.00 (+0.00)"})).toContain("Flat 0.0%")
  })

  it("describes the time axis of a line chart in the saved zone", () => {
    const html = renderToStaticMarkup(
      <Component
        chart={{
          type: "axis",
          style: "line",
          name_type: "datetime",
          points: [
            {name: "2026-06-12T12:00:00Z", value: 1, value_text: "1"},
            {name: "2026-06-12T13:00:00Z", value: null, value_text: "—"},
          ],
        }}
        timezone="America/Chicago"
      />,
    )

    expect(html).toContain('data-time-axis-start="2026-06-12T12:00:00Z"')
    expect(html).toContain('data-time-axis-end="2026-06-12T13:00:00Z"')
    expect(html).toContain('data-time-axis-zone="America/Chicago"')
  })

  it("falls back to the canonical UTC instant when Intl is unavailable or unusable", () => {
    const canonical = "2026-08-30T18:00:00Z"

    expect(
      DashboardPanelChart.dashboardPanelTimeLabel(canonical, {
        timeZone: "America/Chicago",
        style: "tooltip",
        intl: {},
      }),
    ).toBe(canonical)

    vi.stubGlobal("Intl", undefined)

    expect(
      DashboardPanelChart.dashboardPanelTimeLabel(canonical, {
        timeZone: "America/Chicago",
        style: "tooltip",
      }),
    ).toBe(canonical)
  })
})
