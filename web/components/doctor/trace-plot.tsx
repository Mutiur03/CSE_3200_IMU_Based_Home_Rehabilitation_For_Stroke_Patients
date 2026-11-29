"use client";
import { useEffect, useRef } from "react";
import * as echarts from "echarts";
import type { Schemas } from "@/lib/api";

/** Resolve a theme CSS variable to a concrete color string the chart can use. */
function cssColor(v: string): string {
  const el = document.createElement("span");
  el.style.color = `var(${v})`;
  document.body.appendChild(el);
  const c = getComputedStyle(el).color;
  el.remove();
  return c;
}

export function TracePlot({ trace }: { trace: Schemas["Trace"] }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    // Canvas, no per-series sampling: every series keeps a point at every time, so the hover box always lists all of them.
    const chart = echarts.init(el, undefined, { renderer: "canvas" });
    const text = cssColor("--foreground");
    const muted = cssColor("--muted-foreground");
    const border = cssColor("--border");
    const axis = { color: muted, fontSize: 11 };
    const line = { lineStyle: { color: border, width: 1 } };
    const hasLoad = trace.points.some((p) => p.load != null);
    const fmt = (v: unknown, unit: string, dp: number) => (typeof v === "number" ? `${v.toFixed(dp)} ${unit}` : "–");
    // Angles on top, force in its own strip below; both share the time axis (and zoom).
    const grids = hasLoad
      ? [{ left: 40, right: 12, top: 26, height: 150 }, { left: 40, right: 12, top: 204, height: 70 }]
      : [{ left: 40, right: 12, top: 26, bottom: 54 }];
    const yBase = { nameTextStyle: { ...axis, align: "left" as const }, axisLabel: axis, axisLine: { show: false }, axisTick: { show: false }, splitLine: line, splitNumber: 3 };
    chart.setOption({
      animation: false,
      textStyle: { color: text },
      color: [cssColor("--chart-1"), cssColor("--chart-2"), cssColor("--chart-3")],
      grid: grids,
      legend: { top: 0, right: 0, icon: "roundRect", itemWidth: 14, itemHeight: 3, textStyle: { color: muted, fontSize: 12 } },
      axisPointer: { link: [{ xAxisIndex: "all" }] },
      tooltip: {
        trigger: "axis",
        backgroundColor: cssColor("--popover"),
        borderColor: border,
        borderWidth: 1,
        extraCssText: "box-shadow:none;border-radius:8px;",
        textStyle: { color: text, fontSize: 12 },
        axisPointer: { lineStyle: { color: border } },
        formatter: (ps: { axisValue: number; marker: string; seriesName: string; value: [number, number | null]; seriesIndex: number }[]) =>
          `${Number(ps[0]?.axisValue).toFixed(1)} s<br/>` +
          [...ps].sort((a, b) => a.seriesIndex - b.seriesIndex).map((p) => `${p.marker}${p.seriesName} <b style="float:right;margin-left:16px">${p.seriesIndex === 2 ? fmt(p.value[1], "kg", 2) : fmt(p.value[1], "°", 0)}</b>`).join("<br/>"),
      },
      xAxis: grids.map((_, i) => ({
        type: "value",
        gridIndex: i,
        min: "dataMin",
        name: i === grids.length - 1 ? "time (s)" : "",
        nameLocation: "middle",
        nameGap: 24,
        nameTextStyle: axis,
        axisLabel: { ...axis, show: i === grids.length - 1 },
        axisLine: line,
        axisTick: { show: false },
        splitLine: { show: false },
      })),
      yAxis: [
        { ...yBase, gridIndex: 0, name: "angle (°)" },
        ...(hasLoad ? [{ ...yBase, gridIndex: 1, name: "grip (kg)", min: 0, splitNumber: 2 }] : []),
      ],
      dataZoom: [
        { type: "inside", xAxisIndex: grids.map((_, i) => i) },
        {
          type: "slider",
          xAxisIndex: grids.map((_, i) => i),
          height: 12,
          bottom: 4,
          showDetail: false,
          borderColor: "transparent",
          backgroundColor: cssColor("--muted"),
          fillerColor: border,
          dataBackground: { lineStyle: { opacity: 0 }, areaStyle: { opacity: 0 } },
          selectedDataBackground: { lineStyle: { opacity: 0 }, areaStyle: { opacity: 0 } },
          handleStyle: { color: cssColor("--card"), borderColor: cssColor("--input") },
          moveHandleSize: 0,
          brushSelect: false,
        },
      ],
      series: [
        { name: "Forearm lift (pitch)", type: "line", showSymbol: false, lineStyle: { width: 1.25 }, data: trace.points.map((p) => [p.t_s, p.pitch]) },
        { name: "Forearm turn (roll)", type: "line", showSymbol: false, lineStyle: { width: 1.25 }, data: trace.points.map((p) => [p.t_s, p.roll]) },
        ...(hasLoad ? [{ name: "Grip force", type: "line", xAxisIndex: 1, yAxisIndex: 1, showSymbol: false, lineStyle: { width: 1.25 }, areaStyle: { opacity: 0.12 }, data: trace.points.map((p) => [p.t_s, p.load ?? null]) }] : []),
      ],
    });
    const ro = new ResizeObserver(() => chart.resize());
    ro.observe(el);
    return () => {
      ro.disconnect();
      chart.dispose();
    };
  }, [trace]);
  return <div ref={ref} className="h-[21.5rem] w-full break-inside-avoid" role="img" aria-label={`Forearm pitch, roll and grip force over time, ${trace.points.length} samples at ${trace.rate_hz} Hz. Scroll or drag the slider to zoom.`} />;
}
